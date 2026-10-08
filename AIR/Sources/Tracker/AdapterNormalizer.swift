import Foundation

/// One line of `mediaremote-adapter stream` output plus its receipt time.
public struct AdapterMessage {
    public var receivedAt: Date
    public var diff: Bool
    public var payload: [String: Any]
    public init(receivedAt: Date, diff: Bool, payload: [String: Any]) {
        self.receivedAt = receivedAt; self.diff = diff; self.payload = payload
    }
}

/// Parsed `contentItemIdentifier`: `<queue>:<loop>:<item>`; `loop` is empty for a first play.
/// Observed: `63660::22869`, loop → `63660:1:22869`; queued twice → `CFSH6ct3v2P::88686`.
struct ItemID: Equatable {
    var queue: String
    var loop: Int
    var item: String

    init?(_ s: String?) {
        guard let s else { return nil }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        if parts[1].isEmpty { loop = 0 } else if let n = Int(parts[1]) { loop = n } else { return nil }
        queue = String(parts[0]); item = String(parts[2])
    }

    func isRepeatLoop(of prev: ItemID) -> Bool { queue == prev.queue && item == prev.item && loop > prev.loop }
}

/// Turns adapter stream messages into `PlaybackEvent`s. Filters to Music.app, merges diffs,
/// and tracks a position anchor so position can be extrapolated (the adapter sends no periodic updates).
public struct AdapterNormalizer {
    public static let musicBundleID = "com.apple.Music"
    /// Elapsed-time jumps larger than this versus extrapolation count as seek / wrap.
    public var seekTolerance = 2.0
    public var repeatTail = 5.0
    public var repeatHead = 3.0

    struct Snapshot { var track: TrackInfo; var rate: Double; var elapsed: Double; var timestamp: Date? }

    private var raw: [String: Any] = [:]
    private var current: Snapshot?
    private var anchor = (at: Date.distantPast, pos: 0.0, rate: 0.0)
    private static let iso = ISO8601DateFormatter()

    public init() {}

    public var isPlaying: Bool { current != nil && anchor.rate > 0 }

    func extrapolated(at t: Date) -> Double {
        anchor.pos + max(0, t.timeIntervalSince(anchor.at)) * anchor.rate
    }

    static func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

    static func snapshot(from raw: [String: Any]) -> Snapshot? {
        guard raw["bundleIdentifier"] as? String == musicBundleID, let title = raw["title"] as? String else { return nil }
        var catalog: String?, library: String?
        var id: Int64?
        if let n = raw["uniqueIdentifier"] as? NSNumber { id = n.int64Value }
        else if let s = raw["uniqueIdentifier"] as? String { id = Int64(s) }
        if let id {
            // Heuristic (1 catalog sample so far): catalog song IDs are positive and ≤ 12 digits; library persistent IDs are ~19-digit.
            if id > 0 && id < 1_000_000_000_000 { catalog = String(id) } else { library = String(id) }
        }
        let track = TrackInfo(title: title, artist: raw["artist"] as? String, album: raw["album"] as? String,
                              durationSeconds: num(raw["duration"]), catalogID: catalog, libraryID: library,
                              contentItemID: raw["contentItemIdentifier"] as? String,
                              artworkData: (raw["artworkData"] as? String).flatMap { Data(base64Encoded: $0) })
        return Snapshot(track: track, rate: num(raw["playbackRate"]) ?? 0, elapsed: num(raw["elapsedTime"]) ?? 0,
                        timestamp: (raw["timestamp"] as? String).flatMap { iso.date(from: $0) })
    }

    /// Position from a snapshot when no fresher information exists (attach / new item without elapsedTime).
    private func positionFromSnapshot(_ s: Snapshot, at t: Date) -> Double {
        guard s.rate > 0, let ts = s.timestamp else { return s.elapsed }
        return s.elapsed + max(0, t.timeIntervalSince(ts)) * s.rate
    }

    public mutating func ingest(_ m: AdapterMessage) -> [PlaybackEvent] {
        if m.diff {
            for (k, v) in m.payload { if v is NSNull { raw.removeValue(forKey: k) } else { raw[k] = v } }
        } else {
            raw = m.payload
        }
        let t = m.receivedAt
        let hasElapsed = Self.num(m.payload["elapsedTime"]) != nil

        guard let n = Self.snapshot(from: raw) else {
            // Nothing from Music.app is active: treat as paused, keep the last Music snapshot for comparison.
            guard current != nil, anchor.rate > 0 else { return [] }
            let p = extrapolated(at: t)
            anchor = (t, p, 0)
            return [.rateChanged(at: t, position: p, rate: 0)]
        }
        defer { current = n }

        guard let p = current else {
            let pos = positionFromSnapshot(n, at: t)
            anchor = (t, pos, n.rate)
            return [.trackChanged(n.track, at: t, position: pos, rate: n.rate, cause: .newItem)]
        }

        // Item boundary: contentItemIdentifier changed (or, without one, the track identity did).
        let prevID = ItemID(p.track.contentItemID), newID = ItemID(n.track.contentItemID)
        let idChanged = p.track.contentItemID != n.track.contentItemID
        if idChanged || p.track.identity != n.track.identity {
            let pos = hasElapsed ? n.elapsed : positionFromSnapshot(n, at: t)
            let isLoop = newID != nil && prevID != nil && newID!.isRepeatLoop(of: prevID!)
            anchor = (t, pos, n.rate)
            return [.trackChanged(n.track, at: t, position: pos, rate: n.rate, cause: isLoop ? .repeatLoop : .newItem)]
        }

        var events: [PlaybackEvent] = []
        // Artwork often arrives a moment after the title, as its own diff.
        if !n.track.sameMetadata(as: p.track) || n.track.artworkData != p.track.artworkData { events.append(.trackUpdated(n.track)) }

        let expected = extrapolated(at: t)
        let newPos = hasElapsed ? n.elapsed : expected
        var jumped = false
        if hasElapsed, abs(newPos - expected) > seekTolerance {
            jumped = true
            // With a parseable loop counter it is authoritative: a reset without a counter bump is a seek.
            // Without one, fall back to the brief's rule: natural wrap = end-of-track tail → start.
            let d = n.track.durationSeconds ?? .infinity
            let looksLikeWrap = expected >= d - repeatTail && newPos <= repeatHead
            if newID == nil && looksLikeWrap {
                events.append(.position(at: t, position: newPos, rate: n.rate))
            } else {
                events.append(.seek(at: t, from: expected, to: newPos))
            }
        }
        if n.rate != anchor.rate {
            events.append(.rateChanged(at: t, position: newPos, rate: n.rate))
        } else if hasElapsed && !jumped {
            events.append(.position(at: t, position: newPos, rate: n.rate))
        }
        anchor = (t, newPos, n.rate)
        return events
    }

    /// Periodic heartbeat from the driver while playing: position extrapolated from the last anchor.
    public func tick(at t: Date) -> [PlaybackEvent] {
        guard let c = current, anchor.rate > 0 else { return [] }
        var pos = extrapolated(at: t)
        if let d = c.track.durationSeconds, d > 0 { pos = min(pos, d) }
        return [.position(at: t, position: pos, rate: anchor.rate)]
    }
}
