import Foundation
import Tracker
import ISRCResolver
import Pipeline

/// Everything the engine needs, already constructed. Built from env vars by the CLI, from Settings + Keychain by the app.
public struct EngineConfiguration: Sendable {
    public var supportDirectory: URL
    public var submitUnmatched: Bool
    public var isrc: ISRCLookup
    public var library: LibraryProviding
    public var history: HistoryProviding?
    public var submitter: Submitter
    /// How often queued listens are retried / flushed.
    public var processInterval: TimeInterval
    /// Catch-up from library play counts (docs/CROSS_DEVICE.md). Off unless `catchUp.enabled` and a provider is given; the iOS app supplies one.
    public var playCounts: PlayCountProviding?
    public var catchUp = CatchUpConfig()
    /// Check catch-up listens against other scrobblers before sending them. Off unless the app turns it on.
    public var otherScrobblers = OtherScrobblersConfig.off

    public init(supportDirectory: URL, submitUnmatched: Bool = true, isrc: ISRCLookup, library: LibraryProviding,
                history: HistoryProviding?, submitter: Submitter, processInterval: TimeInterval = 5) {
        self.supportDirectory = supportDirectory; self.submitUnmatched = submitUnmatched; self.isrc = isrc
        self.library = library; self.history = history; self.submitter = submitter; self.processInterval = processInterval
    }
}

public struct NowPlaying: Equatable, Sendable {
    public var track: TrackInfo
    public var isPlaying: Bool
    public var playedSeconds: Double
    /// Seconds of play needed before this becomes a listen (nil while the duration is unknown).
    public var thresholdSeconds: Double?

    public init(track: TrackInfo, isPlaying: Bool, playedSeconds: Double, thresholdSeconds: Double?) {
        self.track = track; self.isPlaying = isPlaying; self.playedSeconds = playedSeconds; self.thresholdSeconds = thresholdSeconds
    }
}

public struct QueueCounts: Equatable, Sendable {
    public var pending = 0, done = 0, skipped = 0, failed = 0
    public init(pending: Int = 0, done: Int = 0, skipped: Int = 0, failed: Int = 0) {
        self.pending = pending; self.done = done; self.skipped = skipped; self.failed = failed
    }
}

public enum EngineEvent: Equatable, Sendable {
    case sourceStatus(SourceStatus)
    case nowPlaying(NowPlaying)
    case playingNowSent(TrackInfo)
    case listenQueued(TrackInfo, startedAt: Date, playedSeconds: Double)
    case listenReport(ProcessReport)
    case queueCounts(QueueCounts)
    case warning(String)
}
