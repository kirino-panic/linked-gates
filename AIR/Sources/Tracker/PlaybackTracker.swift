import Foundation

/// Pure listen-tracking state machine. Feed it `PlaybackEvent`s in time order; it returns outputs.
///
/// Rules (see docs/ARCHITECTURE.md and FINDINGS.md):
/// - Only observed time at rate > 0 accumulates, and only across observation gaps ≤ `maxObservationGap`.
/// - `playingNow` fires when audio actually starts (first rate > 0), not on track change.
/// - `listen` fires once per play instance when played time reaches min(duration/2, 240s).
/// - `listened_at` (`startedAt`) = first-play time minus position at that time.
/// - Repeat: same track, position from the last `repeatTail`s to the first `repeatHead`s with no seek → new instance.
///   (The normalizer resolves the loop-counter case itself and sends `trackChanged(.repeatLoop)`.)
/// - A seek never starts a new listen; played time simply continues.
public struct PlaybackTracker {
    public struct Config {
        public var maxObservationGap = 10.0
        public var repeatTail = 5.0
        public var repeatHead = 3.0
        public var thresholdCap = 240.0
        public init() {}
    }

    struct Instance {
        var track: TrackInfo
        var startedAt: Date?
        var played = 0.0
        var listenSent = false
    }

    public var config: Config
    private var instance: Instance?
    private var lastAt: Date?
    private var lastPos = 0.0
    private var lastRate = 0.0

    public init(config: Config = Config()) { self.config = config }

    public var currentTrack: TrackInfo? { instance?.track }
    public var currentPlayedSeconds: Double { instance?.played ?? 0 }
    public var isPlaying: Bool { instance != nil && lastRate > 0 }

    public static func threshold(duration: Double?, cap: Double = 240) -> Double? {
        guard let d = duration, d > 0 else { return nil }
        return min(d / 2, cap)
    }

    private mutating func advance(to t: Date) {
        defer { lastAt = t }
        guard instance != nil, let la = lastAt else { return }
        let gap = t.timeIntervalSince(la)
        if lastRate > 0, gap > 0, gap <= config.maxObservationGap { instance!.played += gap }
    }

    private mutating func checkListen() -> [TrackerOutput] {
        guard var i = instance, !i.listenSent, let start = i.startedAt,
              let th = Self.threshold(duration: i.track.durationSeconds, cap: config.thresholdCap),
              i.played >= th else { return [] }
        i.listenSent = true
        instance = i
        return [.listen(i.track, startedAt: start, playedSeconds: i.played)]
    }

    private mutating func begin(_ track: TrackInfo, at t: Date, pos: Double, rate: Double) -> [TrackerOutput] {
        instance = Instance(track: track)
        lastAt = t; lastPos = pos; lastRate = rate
        guard rate > 0 else { return [] }
        instance!.startedAt = t.addingTimeInterval(-pos)
        return [.playingNow(track)]
    }

    public mutating func handle(_ event: PlaybackEvent) -> [TrackerOutput] {
        switch event {
        case let .trackChanged(track, at, pos, rate, _):
            advance(to: at)
            var out = checkListen()
            out += begin(track, at: at, pos: pos, rate: rate)
            return out

        case let .trackUpdated(track):
            guard instance != nil else { return [] }
            instance!.track = track
            return checkListen()

        case let .position(at, pos, rate):
            guard let inst = instance else { return [] }
            advance(to: at)
            var out = checkListen()
            if rate > 0, lastRate > 0, let d = inst.track.durationSeconds,
               lastPos >= d - config.repeatTail, pos <= config.repeatHead {
                out += begin(inst.track, at: at, pos: pos, rate: rate)
            } else {
                lastPos = pos; lastRate = rate
            }
            return out

        case let .rateChanged(at, pos, rate):
            guard instance != nil else { return [] }
            advance(to: at)
            var out = checkListen()
            lastPos = pos; lastRate = rate
            if rate > 0, instance!.startedAt == nil {
                instance!.startedAt = at.addingTimeInterval(-pos)
                out.append(.playingNow(instance!.track))
            }
            return out

        case let .seek(at, _, to):
            guard instance != nil else { return [] }
            advance(to: at)
            lastPos = to
            return checkListen()
        }
    }
}
