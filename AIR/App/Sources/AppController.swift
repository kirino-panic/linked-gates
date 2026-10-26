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

/// The Mac shell: everything portable lives in `AppCore` (shared with the iPhone app); this adds what only the Mac has, namely the onboarding
/// window, launch at login, the menu-bar icon state and the developer probes.
@MainActor @Observable
final class AppController: AccountsActions {
    @ObservationIgnored private let core: AppCore
    var settings: AppSettings { core.settings }
    var model: EngineModel { core.model }
    var setup: SetupStatus { core.setup }
    var setupMessage: String? { core.setupMessage }
    private var launchAtLoginState = SMAppService.mainApp.status == .enabled

    @ObservationIgnored private var onboardingWindow: NSWindow?
    @ObservationIgnored private let log = Logger(subsystem: "app.melodiniq", category: "app")
    @ObservationIgnored private var supportDirectory: URL { core.supportDirectory }

    init() {
        core = AppCore(makeSource: {
            guard let dir = Bundle.main.resourceURL?.appendingPathComponent("adapter") else { return nil }
            return AdapterSource(adapterDirectory: dir, includeArtwork: true)
        })
    }

    var menuBarSymbol: String {
        if case .unavailable = model.sourceStatus { return "exclamationmark.triangle" }
        if model.counts.failed > 0 { return "exclamationmark.triangle" }
        return "music.note"
    }

    // MARK: lifecycle

    func start() async {
        if CommandLine.arguments.contains("--probe-musickit") { await probeMusicKit() }
        if CommandLine.arguments.contains("--probe-listenbrainz") { await probeListenBrainz() }
        if CommandLine.arguments.contains("--probe-keychain") { await probeKeychain(cleanup: CommandLine.arguments.contains("--cleanup")) }
        await core.start()
        if !settings.finishedOnboarding { showOnboarding() }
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

    /// Developer diagnostic (`Melodiniq --probe-listenbrainz`): READ-ONLY questions about the configured server, answered from its own responses:
    /// are our custom `additional_info` keys returned, does it store a listen submitted twice once or twice, how do `max_ts` / `min_ts` behave, is reading public?
    /// Makes only GET requests. The report holds counts and timestamps, not track titles.
    private func probeListenBrainz() async {
        var lines: [String] = []
        func finish() {
            let report = lines.joined(separator: "\n")
            log.notice("ListenBrainz probe:\n\(report, privacy: .public)")
            try? report.write(to: supportDirectory.appendingPathComponent("listenbrainz-probe.txt"), atomically: true, encoding: .utf8)
        }
        do {
            let sub = try core.makeSubmitter()
            lines.append("server: \(sub.baseURL.host ?? "?")")
            guard case let .valid(name?) = try await sub.validateToken() else { lines.append("validate-token: no user name returned; cannot continue"); return finish() }
            let listens = try await sub.recentListens(user: name, count: 100)
            lines.append("newest listens returned: \(listens.count) (requested 100)")
            guard !listens.isEmpty else { lines.append("no listens to analyse"); return finish() }

            // 1) Does the server hand our custom keys back?
            func has(_ k: String) -> Int { listens.filter { $0.additionalInfo[k] != nil }.count }
            lines.append("with `apple_music_id` (a key ListenBrainz does not define): \(has("apple_music_id"))")
            lines.append("with `isrc`: \(has("isrc"))   with `duration_ms`: \(has("duration_ms"))   with `origin_url`: \(has("origin_url"))")
            lines.append("with `submission_client` = melodiniq: \(listens.filter { $0.additionalInfo["submission_client"] == "melodiniq" }.count)")

            // 2) Duplicates: two listens were each submitted twice (same listened_at, same track) by an earlier bug. Stored once or twice?
            let groups = Dictionary(grouping: listens, by: { "\($0.listenedAt)|\($0.trackName)" })
            let dupGroups = groups.filter { $0.value.count > 1 }
            lines.append("same (listened_at, track) appearing more than once: \(dupGroups.count) group(s)")
            for known in [1791404768, 1791405130] {
                let n = listens.filter { $0.listenedAt == known }.count
                lines.append("known double-submitted listen @\(known): stored \(n) time(s) (in the newest 100)")
            }
            lines.append("newest-first order: \(zip(listens, listens.dropFirst()).allSatisfy { $0.listenedAt >= $1.listenedAt })")

            // 3) Time bounds: max_ts / min_ts behaviour (the docs say never both).
            let mid = listens[listens.count / 2].listenedAt
            let below = try await sub.recentListens(user: name, count: 5, maxTimestamp: mid)
            lines.append("max_ts=\(mid): \(below.count) listens, all <= max_ts: \(below.allSatisfy { $0.listenedAt <= mid }), all < max_ts: \(below.allSatisfy { $0.listenedAt < mid }), first=\(below.first?.listenedAt ?? 0)")
            let above = try await sub.recentListens(user: name, count: 5, minTimestamp: mid)
            lines.append("min_ts=\(mid): \(above.count) listens, all >= min_ts: \(above.allSatisfy { $0.listenedAt >= mid }), range \(above.map(\.listenedAt).min() ?? 0)...\(above.map(\.listenedAt).max() ?? 0), is it the oldest after min_ts or the newest? newest overall=\(listens.first!.listenedAt)")

            // 4) Is reading public? (no Authorization header, status code only)
            var comps = URLComponents(url: sub.baseURL, resolvingAgainstBaseURL: false)!
            comps.path = "/1/user/\(name)/listens"; comps.queryItems = [URLQueryItem(name: "count", value: "1")]
            if let url = comps.url, let (_, resp) = try? await URLSession.shared.data(from: url), let http = resp as? HTTPURLResponse {
                lines.append("unauthenticated GET of the same endpoint: HTTP \(http.statusCode)")
            } else { lines.append("unauthenticated GET: failed to connect") }
        } catch {
            lines.append("probe failed: \(error)")
        }
        finish()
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

    func connectAppleMusic() async -> String? { await core.connectAppleMusic(beforeSheet: { [weak self] in self?.bringToFront() }) }
    func saveListenBrainzToken(_ token: String) async -> ServerCheck { await core.saveListenBrainzToken(token) }
    func testServer() async -> ServerCheck { await core.testServer() }
    func testOtherScrobblers() async -> ServerCheck { await core.testOtherScrobblers() }
}
