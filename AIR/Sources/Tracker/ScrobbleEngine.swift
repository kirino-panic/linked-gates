import Foundation

/// Normalizer + tracker wired together. One code path for the live driver and for log replay.
public struct ScrobbleEngine {
    public struct Step {
        public var events: [PlaybackEvent] = []
        public var outputs: [TrackerOutput] = []
    }

    public private(set) var normalizer = AdapterNormalizer()
    public private(set) var tracker: PlaybackTracker

    public init(config: PlaybackTracker.Config = .init()) { tracker = PlaybackTracker(config: config) }

    public mutating func ingest(_ message: AdapterMessage) -> Step { run(normalizer.ingest(message)) }

    /// Call roughly once a second while the app runs; it only produces events while Music.app is playing.
    public mutating func tick(at now: Date) -> Step { run(normalizer.tick(at: now)) }

    private mutating func run(_ events: [PlaybackEvent]) -> Step {
        var step = Step(events: events)
        for e in events { step.outputs += tracker.handle(e) }
        return step
    }
}
