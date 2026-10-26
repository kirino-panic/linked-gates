import SwiftUI
import MelodiniqCore
import Pipeline
import Tracker
import MelodiniqStrings

/// Sample data for SwiftUI previews and the screenshot harness.
public enum PreviewData {
    static let now = Date()

    public static func track(_ title: String, _ artist: String, album: String = "Single", catalog: String? = "1474354201", duration: Double = 224, artwork: Data? = nil) -> TrackInfo {
        TrackInfo(title: title, artist: artist, album: album, durationSeconds: duration, catalogID: catalog, libraryID: catalog == nil ? "-7962538808033125492" : nil, artworkData: artwork)
    }

    public static func records() -> [ListenRecord] {
        [
            ListenRecord(id: 9, listenedAt: now.addingTimeInterval(-90), track: track("Delete", "Ninajirachi", album: "I Love My Computer"), state: "done", outcome: "submitted with ISRC QMBZ92546839"),
            ListenRecord(id: 8, listenedAt: now.addingTimeInterval(-9 * 60), track: track("Song P", "Artist J", album: "Album K", catalog: nil), state: "failed", outcome: "server rejected it (HTTP 400): missing artist_name"),
            ListenRecord(id: 7, listenedAt: now.addingTimeInterval(-24 * 60), track: track("Song L", "Artist L", album: "Album C"), state: "pending", outcome: "retry: Server unreachable"),
            ListenRecord(id: 6, listenedAt: now.addingTimeInterval(-52 * 60), track: track("Home Recording", "Me", album: "Demos", catalog: nil), state: "done", outcome: "submitted unmatched: noCatalogLink"),
            ListenRecord(id: 5, listenedAt: now.addingTimeInterval(-3 * 3600), track: track("Yeah I Guess", "Anamanaguchi", album: "Yeah I Guess - Single"), state: "done", outcome: "submitted with ISRC US3R42653899"),
            ListenRecord(id: 4, listenedAt: now.addingTimeInterval(-26 * 3600), track: track("Voice Memo 14", "Me", album: "", catalog: nil), state: "skipped", outcome: "unmatched: notInLibrary"),
        ]
    }

    public static func playing(played: Double = 61, duration: Double = 224, catalog: String? = "1474354201", isPlaying: Bool = true, artwork: Data? = nil) -> NowPlaying {
        let t = track("Keep Your Cool, Man", "Riley!", album: "Keep Your Cool", catalog: catalog, duration: duration, artwork: artwork)
        return NowPlaying(track: t, isPlaying: isPlaying, playedSeconds: played, thresholdSeconds: duration / 2)
    }

    @MainActor public static func model(status: SourceStatus = .running, nowPlaying: NowPlaying? = playing(), records: [ListenRecord]? = nil) -> EngineModel {
        let r = records ?? self.records()
        return EngineModel(previewStatus: status, nowPlaying: nowPlaying,
                           counts: QueueCounts(pending: r.filter { $0.state == "pending" }.count, done: r.filter { $0.state == "done" }.count,
                                               skipped: r.filter { $0.state == "skipped" }.count, failed: r.filter { $0.state == "failed" }.count),
                           recent: r)
    }
}

@MainActor @Observable
public final class MockAccounts: AccountsActions {
    public var setup: SetupStatus
    public var launchAtLogin = true
    public init(setup: SetupStatus = SetupStatus(signedInToAppleMusic: true, hasServerConfig: true)) { self.setup = setup }
    public func connectAppleMusic() async -> String? { setup.signedInToAppleMusic = true; return nil }
    public func saveListenBrainzToken(_ token: String) async -> ServerCheck { setup.hasServerConfig = true; return ServerCheck(Str.appServerConnectedAs.with("alice"), ok: true) }
    public func testServer() async -> ServerCheck { ServerCheck(Str.appServerConnectedAs.with("alice"), ok: true) }
    public func testOtherScrobblers() async -> ServerCheck { ServerCheck(Str.appOtherScrobblersChecking.with("alice"), ok: true) }
}
