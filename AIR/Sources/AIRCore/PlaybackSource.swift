import Foundation
import Tracker

public enum SourceStatus: Equatable, Sendable {
    case starting
    case running
    /// The source cannot observe playback (adapter missing, self-test failed, permission denied...). The text is user-facing.
    case unavailable(String)
    case restarting(String)
}

public enum SourceError: Error, Equatable, Sendable {
    case adapterNotFound(String)
    case selfTestFailed(Int32)
}

/// Where playback comes from. One implementation per edition:
/// the mediaremote-adapter (Mac, direct download), public-API scripting (Mac App Store), MusicKit (iOS, shelved).
/// A source normalizes its own raw feed into `PlaybackEvent`s and owns its heartbeat: while audio plays it must emit
/// a `.position` event about once a second (the tracker does not credit gaps over 10s).
public protocol PlaybackSource: Sendable {
    var displayName: String { get }
    func start() async throws -> (events: AsyncStream<PlaybackEvent>, status: AsyncStream<SourceStatus>)
    func stop() async
}
