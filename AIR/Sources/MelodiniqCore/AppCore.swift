import Foundation
import Observation
import os
import ISRCResolver
import MusicUser
import Pipeline
import MusicKitBridge
import MelodiniqStrings

/// Everything an app shell needs that is not specific to a platform: settings, the Keychain-backed secrets, setup status, the engine's life
/// cycle (restarted, debounced, when a setting that shapes it changes), and the account actions the Settings and onboarding screens call.
/// A shell supplies how to make its `PlaybackSource` (and, on iPhone, the play-count provider for catch-up) and adds what is its own:
/// windows and launch-at-login on the Mac, scenes and foreground hooks on the iPhone.
@MainActor @Observable
public final class AppCore {
    public let settings: AppSettings
    /// The app's own Keychain items, named after its bundle ID (the CLI has separate ones), so later builds signed by the same team are trusted.
    public let secrets: Secrets
    public private(set) var model = EngineModel(previewStatus: .starting)
    public private(set) var setup = SetupStatus()
    public let supportDirectory: URL

    @ObservationIgnored private let makeSource: @MainActor () -> PlaybackSource?
    @ObservationIgnored private let playCounts: PlayCountProviding?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    @ObservationIgnored private let log = Logger(subsystem: "app.melodiniq", category: "app")

    public init(settings: AppSettings? = nil, secrets: Secrets? = nil, supportDirectory: URL = EnvironmentConfiguration.defaultSupportDirectory(),
                playCounts: PlayCountProviding? = nil, makeSource: @escaping @MainActor () -> PlaybackSource?) {
        self.settings = settings ?? AppSettings()
        self.secrets = secrets ?? Secrets.keychain(prefix: Bundle.main.bundleIdentifier ?? "com.melodiniq")
        self.supportDirectory = supportDirectory
        self.playCounts = playCounts
        self.makeSource = makeSource
    }

    // MARK: derived UI state

    public var setupMessage: String? {
        // On the iPhone "Settings" alone could mean the iOS Settings app, so the message names the tab.
        #if os(iOS)
        if !setup.signedInToAppleMusic { return Str.phoneSetupNeedsAppleMusic.text }
        if !setup.hasServerConfig { return Str.phoneSetupNeedsServer.text }
        #else
        if !setup.signedInToAppleMusic { return Str.appSetupNeedsAppleMusic.text }
        if !setup.hasServerConfig { return Str.appSetupNeedsServer.text }
        #endif
        return nil
    }

    // MARK: lifecycle

    /// Read the setup state, start watching settings, start the engine.
    public func start() async {
        await refreshSetup()
        watchSettings()
        await restartEngine()
    }

    public func refreshSetup() async { setup = await SettingsConfiguration.setupStatus(settings: settings, secrets: secrets) }

    public func restartEngine() async {
        runTask?.cancel()
        await model.stop()
        guard setup.canRun else {
            model = EngineModel(previewStatus: .starting)
            return
        }
        do {
            let config = try await SettingsConfiguration.make(settings: settings, secrets: secrets, supportDirectory: supportDirectory, playCounts: playCounts)
            guard let source = makeSource() else { return }
            let m = EngineModel(engine: MelodiniqEngine(configuration: config, source: source))
            model = m
            runTask = Task { [log] in
                do { try await m.run() } catch { log.error("engine stopped: \(error.localizedDescription, privacy: .public)") }
            }
            log.info("engine started (server configured: \(self.setup.hasServerConfig), submitUnmatched: \(self.settings.submitUnmatched), catch-up: \(config.catchUp.enabled))")
        } catch {
            log.error("could not start engine: \(error.localizedDescription, privacy: .public)")
            model = EngineModel(previewStatus: .unavailable("\(error)"))
        }
    }

    /// Settings that change how the engine is built restart it (debounced, so typing a URL doesn't restart per keystroke).
    private func watchSettings() {
        withObservationTracking {
            _ = (settings.submitUnmatched, settings.listenBrainzURL, settings.allowPlainHTTP, settings.catchUpEnabled,
                 settings.checkOtherScrobblers, settings.otherScrobblersUser, settings.otherScrobblersWaitMinutes)
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleRestart(); self?.watchSettings() }
        }
    }

    public func scheduleRestart() {
        restartTask?.cancel()
        restartTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await refreshSetup()
            await restartEngine()
        }
    }

    // MARK: account actions (the shell's `AccountsActions` forwards to these)

    /// Ask Apple for access, then prove the whole credential path with a real lookup before calling it connected.
    /// `beforeSheet` is the shell's chance to come to the front first (the Mac app is an accessory app, so Apple's sheet needs that).
    public func connectAppleMusic(beforeSheet: @MainActor () -> Void = {}) async -> String? {
        beforeSheet()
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

    public func makeSubmitter() throws -> ListenBrainzSubmitter {
        guard let url = URL(string: settings.listenBrainzURL.trimmingCharacters(in: .whitespaces)), url.host != nil else {
            throw ListenBrainzSubmitter.ConfigError.badURL(settings.listenBrainzURL)
        }
        guard let token = try secrets.listenBrainzToken.load(), !token.isEmpty else { throw MusicUserError.noUserToken }
        return try ListenBrainzSubmitter(baseURL: url, token: token, allowHTTPHosts: settings.allowPlainHTTP ? Set([url.host].compactMap { $0 }) : [])
    }

    public func saveListenBrainzToken(_ token: String) async -> ServerCheck {
        do { try secrets.listenBrainzToken.save(token.trimmingCharacters(in: .whitespacesAndNewlines)) }
        catch { return ServerCheck(Str.appKeychainFailed.with("\(error)"), ok: false) }
        await refreshSetup()
        let result = await testServer()
        scheduleRestart()
        return result
    }

    /// Private-network hosts are what Local Network privacy applies to.
    static func isLocalNetwork(_ host: String?) -> Bool {
        guard let h = host?.lowercased() else { return false }
        if h.hasSuffix(".local") || !h.contains(".") { return true }
        let p = h.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || (p[0] == 192 && p[1] == 168) || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 169 && p[1] == 254)
    }

    /// The status line under "Improve compatibility with other scrobblers": can the account's listens be read, and whose are they.
    public func testOtherScrobblers() async -> ServerCheck {
        let submitter: Submitter = (try? makeSubmitter()) ?? NoServerSubmitter()
        guard let account = SettingsConfiguration.otherScrobblersAccount(user: settings.otherScrobblersUser, submitter: submitter) else {
            return ServerCheck(Str.appOtherScrobblersNeedsAccount.text, ok: false)
        }
        var name: String?
        do {
            guard let user = try await account.user() else { return ServerCheck(Str.appOtherScrobblersNoUser.text, ok: false) }
            name = user
            _ = try await account.reader.listens(user: user, maxTimestamp: Int(Date().timeIntervalSince1970), count: 1)
            return ServerCheck(Str.appOtherScrobblersChecking.with(user), ok: true)
        } catch SubmitError.rejected {
            return ServerCheck(name.map { Str.appOtherScrobblersUnreadable.with($0) } ?? Str.appOtherScrobblersNoUser.text, ok: false)
        } catch {
            log.error("other-scrobblers check failed: \(String(reflecting: error), privacy: .public)")
            return ServerCheck(Str.appServerUnreachable.with(error.localizedDescription), ok: false)
        }
    }

    public func testServer() async -> ServerCheck {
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
