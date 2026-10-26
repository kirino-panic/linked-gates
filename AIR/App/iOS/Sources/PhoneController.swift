import Foundation
import SwiftUI
import os
import Pipeline
import MelodiniqCore
import MelodiniqUI
import SystemPlayerSource

/// The iPhone shell. Everything portable is in `AppCore` (shared with the Mac app); this supplies the iOS playback source and the media-library
/// play counts, and the foreground hook that triggers catch-up.
@MainActor @Observable
final class PhoneController: AccountsActions {
    @ObservationIgnored private let core: AppCore
    var settings: AppSettings { core.settings }
    var model: EngineModel { core.model }
    var setup: SetupStatus { core.setup }
    var setupMessage: String? { core.setupMessage }

    @ObservationIgnored private var lastCatchUp = Date.distantPast
    @ObservationIgnored private let log = Logger(subsystem: "app.melodiniq", category: "app")

    init() {
        // Developer aid: launch with `-recordSessions YES` and every system-player reading is written to Documents/session-<time>.jsonl,
        // which replays through SystemPlayerNormalizer + PlaybackTracker on the Mac (docs/PORTABILITY.md §8).
        let record: URL? = UserDefaults.standard.bool(forKey: "recordSessions")
            ? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
                .appendingPathComponent("session-\(ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")).jsonl")
            : nil
        core = AppCore(playCounts: MediaLibraryPlayCounts(), makeSource: { SystemPlayerSource(recordTo: record) })
    }

    func start() async { await core.start() }

    /// Called whenever the app returns to the foreground: plays made while it was suspended are reconstructed from the library's play counts
    /// (a no-op unless the user turned catch-up on). Throttled: it is cheap, but there is no use in running it again within a minute.
    func becameActive() async {
        guard Date().timeIntervalSince(lastCatchUp) > 60 else { return }
        lastCatchUp = Date()
        await model.catchUp()
    }

    // MARK: AccountsActions

    /// Launch at login is a Mac idea; the iPhone settings screen never shows it.
    var launchAtLogin: Bool { get { false } set {} }

    func connectAppleMusic() async -> String? { await core.connectAppleMusic() }
    func saveListenBrainzToken(_ token: String) async -> ServerCheck { await core.saveListenBrainzToken(token) }
    func testServer() async -> ServerCheck { await core.testServer() }
    func testOtherScrobblers() async -> ServerCheck { await core.testOtherScrobblers() }
}
