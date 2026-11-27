import Foundation
import CryptoKit
import Tracker

// Catch-up from library play counts (docs/CROSS_DEVICE.md §2, FINDINGS.md "Third spike run").
//
// While the app is suspended nothing is observed, but the library's play count still rises for every completed play, and `lastPlayedDate`
// is when the last of them ended. Snapshot the counts, diff on the next run, subtract the plays this device saw live, and what is left are
// plays nobody observed: `reconstructed` listens whose times are estimates (`timing: estimated`, method "play-count-diff").
// Library songs only (no library item, no count), and nothing here ever backfills history: the first snapshot is only a baseline.

/// One library song as a platform adapter reports it (iOS: `MPMediaItem`; a Mac provider would use the iTunes library).
public struct PlayCountItem: Equatable, Codable, Sendable {
    public var catalogID: String?
    public var libraryID: String?
    public var title: String
    public var artist: String?
    public var album: String?
    public var durationSeconds: Double?
    public var playCount: Int
    public var lastPlayed: Date?
    /// When the song was added to the library. A song missing from the baseline but added after it had no count then (optional: baselines
    /// saved before this field existed decode without it).
    public var dateAdded: Date?

    public init(catalogID: String?, libraryID: String?, title: String, artist: String?, album: String?, durationSeconds: Double?,
                playCount: Int, lastPlayed: Date?, dateAdded: Date? = nil) {
        self.catalogID = catalogID; self.libraryID = libraryID; self.title = title; self.artist = artist; self.album = album
        self.durationSeconds = durationSeconds; self.playCount = playCount; self.lastPlayed = lastPlayed; self.dateAdded = dateAdded
    }

    /// From a media-library row. `storeID` is `playbackStoreID`, the exact catalog ID when present ("0" or empty when the song has none);
    /// `persistentID` is the device-local library ID. A zero duration means unknown.
    public init(storeID: String, persistentID: String, title: String, artist: String?, album: String?, durationSeconds: Double?,
                playCount: Int, lastPlayed: Date?, dateAdded: Date? = nil) {
        let hasStore = !storeID.isEmpty && storeID != "0"
        self.init(catalogID: hasStore ? storeID : nil, libraryID: persistentID.isEmpty || persistentID == "0" ? nil : persistentID,
                  title: title, artist: artist, album: album, durationSeconds: (durationSeconds ?? 0) > 0 ? durationSeconds : nil,
                  playCount: playCount, lastPlayed: lastPlayed, dateAdded: dateAdded)
    }

    /// Stable across snapshots. Prefers the catalog ID (exact, shared between devices) over the device-local library ID.
    public var key: String? { catalogID.map { "catalog:\($0)" } ?? libraryID.map { "local:\($0)" } }
}

public struct PlayCountSnapshot: Equatable, Codable, Sendable {
    public var takenAt: Date
    public var items: [PlayCountItem]
    public init(takenAt: Date, items: [PlayCountItem]) { self.takenAt = takenAt; self.items = items }
}

public protocol PlayCountProviding: Sendable {
    func snapshot() async throws -> PlayCountSnapshot
}

/// A listen this device observed live, as far as catch-up needs to know about it.
public struct LiveListenFact: Equatable, Sendable {
    public var track: TrackInfo
    public var listenedAt: Date
    public init(track: TrackInfo, listenedAt: Date) { self.track = track; self.listenedAt = listenedAt }
}

public struct CatchUpConfig: Sendable {
    /// Opt-in. Off means catch-up does nothing at all, not even a baseline, so enabling it later starts from "now".
    public var enabled: Bool
    /// A runaway count (a re-import, a sync) must not turn into hundreds of submissions.
    public var maxPerItem: Int
    /// Apple's count for a finished play can appear well after the play (seen: more than 62 s, under 166 s). So a play that ended up to this
    /// long before the previous snapshot is still a candidate when the count shows up only in the next one.
    public var maxCountLag: TimeInterval
    public init(enabled: Bool = false, maxPerItem: Int = 25, maxCountLag: TimeInterval = 600) {
        self.enabled = enabled; self.maxPerItem = maxPerItem; self.maxCountLag = maxCountLag
    }
}

public struct CatchUpCandidate: Equatable, Sendable {
    public var track: TrackInfo
    public var listenedAt: Date
    public var uuid: UUID
    public var method: String
}

public struct CatchUpSkip: Equatable, Sendable {
    public enum Reason: String, Sendable { case noDuration, futureDate, capped }
    public var key: String
    public var reason: Reason
}

public struct CatchUpPlan: Equatable, Sendable {
    public var candidates: [CatchUpCandidate]
    public var skipped: [CatchUpSkip]
}

public struct CatchUpReport: Equatable, Sendable {
    public var queued: Int
    public var baselineOnly: Bool
    public var skipped: [CatchUpSkip]
}

/// Pure: two snapshots and the plays seen live in, candidates out. Reads no clock and does no I/O.
public enum CatchUpPlanner {
    public static let method = "play-count-diff"

    public static func plan(previous: PlayCountSnapshot?, current: PlayCountSnapshot, live: [LiveListenFact],
                            config: CatchUpConfig = CatchUpConfig(enabled: true)) -> CatchUpPlan {
        guard let previous else { return CatchUpPlan(candidates: [], skipped: []) }
        let before = Dictionary(previous.items.compactMap { i in i.key.map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
        var candidates: [CatchUpCandidate] = [], skipped: [CatchUpSkip] = []

        let windowStart = previous.takenAt.addingTimeInterval(-config.maxCountLag)
        for item in current.items.sorted(by: { ($0.key ?? "") < ($1.key ?? "") }) {
            guard let key = item.key else { continue }
            let oldCount: Int, oldLastPlayed: Date?
            if let old = before[key] {
                (oldCount, oldLastPlayed) = (old.playCount, old.lastPlayed)
            } else if let added = item.dateAdded, added > windowStart {
                // Not in the baseline because it was added since (seen on the device: added part-way through a play made with the app
                // closed), so it had no count then.
                (oldCount, oldLastPlayed) = (0, nil)
            } else {
                continue                                                            // missing from the baseline for another reason: its old count is unknown
            }
            let delta = item.playCount - oldCount
            guard delta > 0 else { continue }                                       // unchanged, or reset/removed
            // Plays this diff can account for ended after the song's previously known last play and no earlier than the lag allowance before
            // the baseline. A rise whose last-played date is older than that did not happen in this window.
            let lowerBound = max(oldLastPlayed ?? .distantPast, windowStart)
            guard let last = item.lastPlayed, last > lowerBound else { continue }
            guard last <= current.takenAt.addingTimeInterval(60) else { skipped.append(.init(key: key, reason: .futureDate)); continue }
            guard let dur = item.durationSeconds, dur > 0 else { skipped.append(.init(key: key, reason: .noDuration)); continue }

            let mine = live.filter { matches($0.track, item) }
            // Apple counts a play when it completes, so a live play is "used up" by the count that follows its end (however late it appears).
            let explained = mine.filter { f in
                let done = f.listenedAt.addingTimeInterval(dur)
                return done > lowerBound && done <= current.takenAt
            }.count
            let unexplained = max(0, delta - explained)
            guard unexplained > 0 else { continue }

            let kept = min(unexplained, config.maxPerItem)
            if kept < unexplained { skipped.append(.init(key: key, reason: .capped)) }
            for k in 0..<kept {
                // `lastPlayed` is when the last counted play ENDED; a listen's time is when it STARTED.
                let start = last.addingTimeInterval(-dur * Double(k + 1)).timeIntervalSince1970.rounded()
                let startDate = Date(timeIntervalSince1970: start)
                guard startDate.addingTimeInterval(dur) > lowerBound else { break }                // would have ended before this window
                if mine.contains(where: { abs($0.listenedAt.timeIntervalSince(startDate)) < dur }) { continue }   // it is a play we saw live
                var track = TrackInfo(title: item.title, artist: item.artist, album: item.album, durationSeconds: dur,
                                      catalogID: item.catalogID, libraryID: item.libraryID)
                track.contentItemID = nil
                candidates.append(.init(track: track, listenedAt: startDate, uuid: identity(key, start), method: method))
            }
        }
        return CatchUpPlan(candidates: candidates.sorted { $0.listenedAt < $1.listenedAt }, skipped: skipped)
    }

    private static func matches(_ t: TrackInfo, _ item: PlayCountItem) -> Bool {
        (t.catalogID != nil && t.catalogID == item.catalogID) || (t.libraryID != nil && t.libraryID == item.libraryID)
    }

    /// The same (song, estimated start) always yields the same UUID, so a repeated or interrupted catch-up queues each listen once.
    static func identity(_ key: String, _ start: Double) -> UUID {
        var b = Array(SHA256.hash(data: Data("melodiniq-catchup|\(key)|\(Int(start))".utf8)).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50      // version 5 layout
        b[8] = (b[8] & 0x3F) | 0x80      // RFC 4122 variant
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}

extension ScrobblePipeline {
    /// Take a play-count snapshot, queue what the diff against the last one shows nobody observed, then make the new snapshot the baseline.
    /// The baseline moves only after the candidates are queued, and queueing is idempotent, so a crash in between costs nothing.
    public func catchUp(provider: PlayCountProviding, config: CatchUpConfig) async throws -> CatchUpReport {
        guard config.enabled else { return CatchUpReport(queued: 0, baselineOnly: false, skipped: []) }
        let current = try await provider.snapshot()
        guard let previous = try loadCatchUpBaseline() else {
            try saveCatchUpBaseline(current)
            return CatchUpReport(queued: 0, baselineOnly: true, skipped: [])
        }
        let plan = CatchUpPlanner.plan(previous: previous, current: current, live: try liveListenFacts(since: previous.takenAt.addingTimeInterval(-86_400)), config: config)
        var queued = 0
        for c in plan.candidates {
            if try insert(track: c.track, listenedAt: c.listenedAt, played: 0, uuid: c.uuid,
                          provenance: .reconstructed, timing: .estimated, timingMethod: c.method).inserted { queued += 1 }
        }
        try saveCatchUpBaseline(current)
        return CatchUpReport(queued: queued, baselineOnly: false, skipped: plan.skipped)
    }
}
