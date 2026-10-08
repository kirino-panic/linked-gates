import AppKit
import SwiftUI
import ServiceManagement
import os
import Tracker
import ISRCResolver
import MusicUser
import Pipeline
import MelodiniqCore
import MelodiniqUI
import MelodiniqStrings
import MusicKitBridge
import AdapterSource

private enum MusicAuthorizationStatusDescription {
    static var current: String { NativeAppleMusic.statusDescription }
}

/// Owns the engine for the lifetime of the app and implements everything the Settings screens ask for.
@MainActor @Observable
final class AppController: AccountsActions {
    let settings = AppSettings()
    /// The app's own Keychain items, named after its bundle ID (the CLI has separate ones), so later builds signed by the same team are trusted.
    let secrets = Secrets.keychain(prefix: Bundle.main.bundleIdentifier ?? "com.melodiniq")
    private(set) var model = EngineModel(previewStatus: .starting)
    private(set) var setup = SetupStatus()
    private var launchAtLoginState = SMAppService.mainApp.status == .enabled

    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    @ObservationIgnored private var onboardingWindow: NSWindow?
    @ObservationIgnored private let log = Logger(subsystem: "app.melodiniq", category: "app")
    @ObservationIgnored private let supportDirectory = EnvironmentConfiguration.defaultSupportDirectory()

    // MARK: derived UI state

    var setupMessage: String? {
        if !setup.signedInToAppleMusic { return Str.appSetupNeedsAppleMusic.text }
        if !setup.hasServerConfig { return Str.appSetupNeedsServer.text }
        return nil
    }

    var menuBarSymbol: String {
        if case .unavailable = model.sourceStatus { return "exclamationmark.triangle" }
        if model.counts.failed > 0 { return "exclamationmark.triangle" }
        return "music.note"
    }

    // MARK: lifecycle

    func start() async {
        if CommandLine.arguments.contains("--probe-musickit") { await probeMusicKit() }
        if CommandLine.arguments.contains("--probe-keychain") { await probeKeychain(cleanup: CommandLine.arguments.contains("--cleanup")) }
        await refreshSetup()
        watchSettings()
        await restartEngine()
        if !settings.finishedOnboarding { showOnboarding() }
    }

    func refreshSetup() async { setup = await SettingsConfiguration.setupStatus(settings: settings, secrets: secrets) }

    func restartEngine() async {
        runTask?.cancel()
        await model.stop()
        guard setup.canRun else {
            model = EngineModel(previewStatus: .starting)
            return
        }
        do {
            let config = try await SettingsConfiguration.make(settings: settings, secrets: secrets, supportDirectory: supportDirectory)
            guard let adapterDir = Bundle.main.resourceURL?.appendingPathComponent("adapter") else { return }
            let engine = MelodiniqEngine(configuration: config, source: AdapterSource(adapterDirectory: adapterDir, includeArtwork: true))
            let m = EngineModel(engine: engine)
            model = m
            runTask = Task { [log] in
                do { try await m.run() } catch { log.error("engine stopped: \(error.localizedDescription, privacy: .public)") }
            }
            log.info("engine started (server configured: \(self.setup.hasServerConfig), submitUnmatched: \(self.settings.submitUnmatched))")
        } catch {
            log.error("could not start engine: \(error.localizedDescription, privacy: .public)")
            model = EngineModel(previewStatus: .unavailable("\(error)"))
        }
    }

    /// Settings that change how the engine is built restart it (debounced, so typing a URL doesn't restart per keystroke).
    private func watchSettings() {
        withObservationTracking {
            _ = (settings.submitUnmatched, settings.listenBrainzURL, settings.allowPlainHTTP)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleRestart(); self?.watchSettings() }
        }
    }

    private func scheduleRestart() {
        restartTask?.cancel()
        restartTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await refreshSetup()
            await restartEngine()
        }
    }

    // MARK: windows

    func bringToFront() { NSApp.activate(ignoringOtherApps: true) }

    private func showOnboarding() {
        let view = OnboardingView(settings: settings, accounts: self) { [weak self] in self?.onboardingWindow?.close() }
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = Str.onboardingWindowTitle.text
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()
        onboardingWindow = window
        bringToFront()
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: AccountsActions

    var launchAtLogin: Bool {
        get { launchAtLoginState }
        set {
            do { if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { log.error("launch at login: \(error.localizedDescription, privacy: .public)") }
            launchAtLoginState = SMAppService.mainApp.status == .enabled
        }
    }

    /// Developer diagnostic (`Melodiniq --probe-keychain [--cleanup]`): does the app trust the Keychain item it created, across rebuilds?
    /// A permission prompt would stall the read, so the elapsed time is part of the verdict.
    private func probeKeychain(cleanup: Bool) async {
        let store = KeychainUserTokenStore(service: "\(Bundle.main.bundleIdentifier ?? "app").probe", account: "probe")
        let started = Date()
        var result: String
        if cleanup { try? store.delete(); result = "cleaned up" }
        else {
            do {
                if store.exists() { result = "item from an earlier build: read \((try store.load()) == "probe-value" ? "ok" : "UNEXPECTED VALUE")" }
                else { try store.save("probe-value"); result = "created, read back \((try store.load()) == "probe-value" ? "ok" : "UNEXPECTED VALUE")" }
            } catch { result = "FAILED \(error)" }
        }
        let report = "pid \(ProcessInfo.processInfo.processIdentifier): \(result) in \(String(format: "%.2f", Date().timeIntervalSince(started)))s"
        log.notice("keychain probe: \(report, privacy: .public)")
        let url = supportDirectory.appendingPathComponent("keychain-probe.txt")
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (old + report + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// Developer diagnostic (`Melodiniq --probe-musickit`): runs the native connect + lookup and writes the verbose outcome to the log
    /// and to Application Support, so a signed build can be checked without clicking through Settings.
    private func probeMusicKit() async {
        let before = String(describing: MusicAuthorizationStatusDescription.current)
        let result = await connectAppleMusic()
        var lines = [
            "bundle: \(Bundle.main.bundleIdentifier ?? "?")",
            "authorization before: \(before)",
            "authorization after: \(String(describing: MusicAuthorizationStatusDescription.current))",
            "catalog lookup via MusicKit: \(result ?? "OK (an ISRC came back)")",
        ]
        if result == nil {
            // The endpoints the engine actually uses, all through MusicKit credentials.
            let api = AppleMusicUserAPI(authorizer: NativeAuthorizer(), transport: MusicKitTransport())
            func count(_ data: Data) -> Int { ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [Any])?.count ?? -1 }
            do {
                let d = try await api.get("/v1/me/library/songs", query: [URLQueryItem(name: "limit", value: "3"), URLQueryItem(name: "include", value: "catalog")])
                lines.append("library songs (+catalog): OK, \(count(d)) returned")
            } catch { lines.append("library songs (+catalog): FAILED \(error)") }
            do {
                let d = try await api.get("/v1/me/recent/played/tracks", query: [URLQueryItem(name: "limit", value: "3"), URLQueryItem(name: "types", value: "songs,library-songs")])
                lines.append("recently played: OK, \(count(d)) returned")
            } catch { lines.append("recently played: FAILED \(error)") }
        }
        // The playback helper inside this signed bundle.
        if let dir = Bundle.main.resourceURL?.appendingPathComponent("adapter") {
            let source = AdapterSource(adapterDirectory: dir)
            do {
                let (_, status) = try await source.start()
                var seen: [String] = []
                var n = 0
                for await s in status { seen.append("\(s)"); n += 1; if n >= 2 { break } }
                lines.append("playback helper: \(seen.joined(separator: " → "))")
            } catch { lines.append("playback helper: FAILED \(error)") }
            await source.stop()
        }
        let report = lines.joined(separator: "\n")
        log.notice("MusicKit probe:\n\(report, privacy: .public)")
        try? report.write(to: supportDirectory.appendingPathComponent("musickit-probe.txt"), atomically: true, encoding: .utf8)
    }

    /// Ask Apple for access, then prove the whole credential path with a real lookup before calling it connected.
    func connectAppleMusic() async -> String? {
        bringToFront()
        guard await NativeAppleMusic.requestAuthorization() else {
            await refreshSetup()
            return Str.appNativeDenied.text
        }
        do {
            let probe = try ISRCResolver(authorizer: NativeAuthorizer(), cachePath: ":memory:",
                                         storefront: await NativeAppleMusic.storefront() ?? "us", transport: MusicKitTransport())
            guard try await probe.resolveISRC("1474354201") != nil else { return Str.appNativeTestFailed.with("no ISRC returned") }
        } catch {
            log.error("native MusicKit test lookup failed: \(String(reflecting: error), privacy: .public)")
            return Str.appNativeTestFailed.with("\(error)")
        }
        await refreshSetup()
        scheduleRestart()
        return nil
    }

    private func makeSubmitter() throws -> ListenBrainzSubmitter {
        guard let url = URL(string: settings.listenBrainzURL.trimmingCharacters(in: .whitespaces)), url.host != nil else {
            throw ListenBrainzSubmitter.ConfigError.badURL(settings.listenBrainzURL)
        }
        guard let token = try secrets.listenBrainzToken.load(), !token.isEmpty else { throw MusicUserError.noUserToken }
        return try ListenBrainzSubmitter(baseURL: url, token: token, allowHTTPHosts: settings.allowPlainHTTP ? Set([url.host].compactMap { $0 }) : [])
    }

    func saveListenBrainzToken(_ token: String) async -> ServerCheck {
        do { try secrets.listenBrainzToken.save(token.trimmingCharacters(in: .whitespacesAndNewlines)) }
        catch { return ServerCheck(Str.appKeychainFailed.with("\(error)"), ok: false) }
        await refreshSetup()
        let result = await testServer()
        scheduleRestart()
        return result
    }

    /// Private-network hosts are what macOS's Local Network privacy applies to.
    private static func isLocalNetwork(_ host: String?) -> Bool {
        guard let h = host?.lowercased() else { return false }
        if h.hasSuffix(".local") || !h.contains(".") { return true }
        let p = h.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || (p[0] == 192 && p[1] == 168) || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 169 && p[1] == 254)
    }

    func testServer() async -> ServerCheck {
        let host = URL(string: settings.listenBrainzURL.trimmingCharacters(in: .whitespaces))?.host
        do {
            switch try await makeSubmitter().validateToken() {
            case let .valid(user): return ServerCheck(user.map { Str.appServerConnectedAs.with($0) } ?? Str.appServerConnected.text, ok: true)
            case .invalid: return ServerCheck(Str.appServerRejected.text, ok: false)
            case .unsupported: return ServerCheck(Str.appServerUnsupported.text, ok: true)
            }
        } catch ListenBrainzSubmitter.ConfigError.notHTTPS {
            return ServerCheck(Str.appServerPlainHTTP.text, ok: false)
        } catch ListenBrainzSubmitter.ConfigError.badURL {
            return ServerCheck(Str.appServerNeedsURL.text, ok: false)
        } catch MusicUserError.noUserToken {
            return ServerCheck(Str.appServerNeedsToken.text, ok: false)
        } catch {
            log.error("server test failed: \(String(reflecting: error), privacy: .public)")
            var message = Str.appServerUnreachable.with(error.localizedDescription)
            if Self.isLocalNetwork(host) { message += "\n\n" + Str.appServerLocalNetworkHint.text }
            return ServerCheck(message, ok: false)
        }
    }
}
