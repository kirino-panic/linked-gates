import Foundation
import Tracker
import ISRCResolver

public protocol Submitter: Sendable {
    /// `kind` is "playing_now" or "single". Throw `SubmitError` (anything else is treated as transient).
    func submit(kind: String, body: Data) async throws
}

public enum SubmitError: Error, Equatable, LocalizedError {
    /// 401/403: the token is wrong or revoked. Retried slowly, and reported loudly: it will not fix itself.
    case unauthorized
    /// 400/422 etc.: the server will never accept this payload. Marked `failed`, never retried.
    case rejected(Int, String)
    case rateLimited(retryAfter: TimeInterval?)
    case transient(String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized: "the server rejected the token (HTTP 401/403)"
        case let .rejected(status, body): "the server rejected the request (HTTP \(status)): \(body.prefix(200))"
        case let .rateLimited(after): "rate limited" + (after.map { " (retry after \(Int($0))s)" } ?? "")
        case let .transient(why): why
        }
    }
}

public struct PendingListen: Equatable, Sendable {
    public var id: Int64
    public var listenedAt: Date
    public var track: TrackInfo
    public var played: Double
    public var attempts: Int
}

public struct ProcessReport: Equatable, Sendable {
    public var id: Int64
    public var title: String
    public var outcome: String
}

/// A row of the persistent queue as the UI shows it: pending / sending / done / skipped / failed.
public struct ListenRecord: Equatable, Sendable, Identifiable {
    public var id: Int64
    public var listenedAt: Date
    public var track: TrackInfo
    public var state: String
    public var outcome: String?

    public init(id: Int64, listenedAt: Date, track: TrackInfo, state: String, outcome: String?) {
        self.id = id; self.listenedAt = listenedAt; self.track = track; self.state = state; self.outcome = outcome
    }
}

public struct PipelineConfig: Sendable {
    /// The user-facing toggle: submit listens whose ISRC can definitively not be found.
    public var submitUnmatched: Bool
    public var backoff: [TimeInterval]
    public init(submitUnmatched: Bool = true, backoff: [TimeInterval] = [30, 120, 600, 3600]) {
        self.submitUnmatched = submitUnmatched; self.backoff = backoff
    }
}

/// Listens are enqueued the moment the tracker emits them (with their real `listened_at`), then enriched with catalog ID + ISRC
/// and submitted. The queue is persistent, so restarts and outages lose nothing.
public actor ScrobblePipeline {
    /// A listen claimed for sending but never finished (crash) becomes eligible again after this long.
    public static let claimTimeout: TimeInterval = 300

    private let config: PipelineConfig
    private let resolver: TrackResolving
    private let submitter: Submitter
    private let db: SQLiteDB
    private let now: @Sendable () -> Date
    /// Set by a 429: the server asked us to back off, so nothing is submitted (for any listen) until then.
    private var pausedUntil: Date?
    private var processing = false
    private var rerunRequested = false

    public init(config: PipelineConfig, resolver: TrackResolving, submitter: Submitter, store: PipelineStore,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.config = config; self.resolver = resolver; self.submitter = submitter; self.now = now
        db = store.db
    }

    static func migrate(_ db: SQLiteDB) throws {
        try db.run("""
        CREATE TABLE IF NOT EXISTS pending_listens (
          id INTEGER PRIMARY KEY AUTOINCREMENT, listened_at REAL NOT NULL, track_json TEXT NOT NULL, played REAL NOT NULL,
          state TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, next_attempt REAL NOT NULL,
          outcome TEXT, created REAL NOT NULL, updated REAL NOT NULL)
        """)
    }

    // MARK: queue

    @discardableResult
    public func enqueue(track: TrackInfo, listenedAt: Date, played: Double) throws -> Int64 {
        let json = String(decoding: try JSONEncoder().encode(track), as: UTF8.self)
        let t = now().timeIntervalSince1970
        return try db.run("INSERT INTO pending_listens (listened_at, track_json, played, next_attempt, created, updated) VALUES (?, ?, ?, ?, ?, ?)",
                          [.double(listenedAt.timeIntervalSince1970), .text(json), .double(played), .double(t), .double(t), .double(t)])
    }

    public func counts() throws -> (pending: Int, done: Int, skipped: Int, failed: Int) {
        let rows = try db.rows("SELECT state, COUNT(*) FROM pending_listens GROUP BY state")
        func n(_ s: String) -> Int { Int(rows.first { $0[0].string == s }?[1].int64 ?? 0) }
        return (n("pending"), n("done"), n("skipped"), n("failed"))
    }

    /// Newest first.
    public func recentListens(limit: Int = 50) throws -> [ListenRecord] {
        try db.rows("SELECT id, listened_at, track_json, state, outcome FROM pending_listens ORDER BY id DESC LIMIT ?", [.int(Int64(limit))]).compactMap { r in
            guard let id = r[0].int64, let at = r[1].dbl, let j = r[2].string, let state = r[3].string,
                  let track = try? JSONDecoder().decode(TrackInfo.self, from: Data(j.utf8)) else { return nil }
            return ListenRecord(id: id, listenedAt: Date(timeIntervalSince1970: at), track: track, state: state, outcome: r[4].string)
        }
    }

    /// Make every waiting listen due now. Called when the engine (re)starts, e.g. right after the user added a server, so listens that were
    /// backing off don't wait out the rest of an hour-long delay.
    public func retryPendingNow() throws {
        try db.run("UPDATE pending_listens SET next_attempt = ?, attempts = 0 WHERE state = 'pending'", [.double(now().timeIntervalSince1970)])
    }

    /// Put a `failed` or `skipped` listen back in the queue (e.g. the user fixed the server, or turned "submit unmatched" on).
    @discardableResult
    public func requeue(id: Int64) throws -> Bool {
        try db.changes("UPDATE pending_listens SET state = 'pending', attempts = 0, next_attempt = ?, updated = ? WHERE id = ? AND state IN ('failed', 'skipped')",
                       [.double(now().timeIntervalSince1970), .double(now().timeIntervalSince1970), .int(id)]) == 1
    }

    func due() throws -> [PendingListen] {
        let t = now().timeIntervalSince1970
        return try db.rows("""
                    SELECT id, listened_at, track_json, played, attempts FROM pending_listens
                    WHERE (state = 'pending' AND next_attempt <= ?) OR (state = 'sending' AND updated < ?)
                    ORDER BY listened_at
                    """, [.double(t), .double(t - Self.claimTimeout)]).compactMap { r in
            guard let id = r[0].int64, let at = r[1].dbl, let j = r[2].string, let played = r[3].dbl, let att = r[4].int64,
                  let track = try? JSONDecoder().decode(TrackInfo.self, from: Data(j.utf8)) else { return nil }
            return PendingListen(id: id, listenedAt: Date(timeIntervalSince1970: at), track: track, played: played, attempts: Int(att))
        }
    }

    /// Atomically take a listen for sending. False if another pass (or process) already has it.
    private func claim(_ id: Int64) throws -> Bool {
        let t = now().timeIntervalSince1970
        return try db.changes("UPDATE pending_listens SET state = 'sending', updated = ? WHERE id = ? AND (state = 'pending' OR (state = 'sending' AND updated < ?))",
                              [.double(t), .int(id), .double(t - Self.claimTimeout)]) == 1
    }

    private func finish(_ id: Int64, state: String, outcome: String) throws {
        try db.run("UPDATE pending_listens SET state = ?, outcome = ?, updated = ? WHERE id = ?",
                   [.text(state), .text(outcome), .double(now().timeIntervalSince1970), .int(id)])
    }

    private func retry(_ p: PendingListen, reason: String, minimumWait: TimeInterval? = nil) throws {
        let wait = max(config.backoff[min(p.attempts, config.backoff.count - 1)], minimumWait ?? 0)
        try db.run("UPDATE pending_listens SET state = 'pending', attempts = attempts + 1, next_attempt = ?, outcome = ?, updated = ? WHERE id = ?",
                   [.double(now().timeIntervalSince1970 + wait), .text("retry: " + reason), .double(now().timeIntervalSince1970), .int(p.id)])
    }

    // MARK: work

    /// Resolve and submit every listen that is due. Call this periodically (a few seconds is fine).
    @discardableResult
    public func processDue() async -> [ProcessReport] {
        // Actors re-enter at every `await` (resolver, network). Without this guard a second call (the timer, or the
        // "threshold just crossed" call) would start while the first is mid-send and read the same row.
        if processing { rerunRequested = true; return [] }
        processing = true
        defer { processing = false }
        var all: [ProcessReport] = []
        repeat {
            rerunRequested = false
            all += await processPass()
        } while rerunRequested
        return all
    }

    private func processPass() async -> [ProcessReport] {
        if let until = pausedUntil, now() < until { return [] }
        pausedUntil = nil
        var reports: [ProcessReport] = []
        var haltPass = false   // rate limit / bad token: every other listen would fail the same way right now
        for p in (try? due()) ?? [] {
            if haltPass { break }
            guard (try? claim(p.id)) == true else { continue }   // another process has it
            let r = await resolver.resolve(p.track, listenedAt: p.listenedAt, now: now())
            do {
                switch r {
                case let .resolved(cid, isrc):
                    try await submit(p, catalogID: cid, isrc: isrc)
                    try finish(p.id, state: "done", outcome: "submitted with ISRC \(isrc)")
                    reports.append(.init(id: p.id, title: p.track.title, outcome: "submitted (ISRC \(isrc))"))
                case let .unmatched(reason, cid):
                    if config.submitUnmatched {
                        try await submit(p, catalogID: cid, isrc: nil)
                        try finish(p.id, state: "done", outcome: "submitted unmatched: \(reason.rawValue)")
                        reports.append(.init(id: p.id, title: p.track.title, outcome: "submitted WITHOUT ISRC (\(reason.rawValue))"))
                    } else {
                        try finish(p.id, state: "skipped", outcome: "unmatched: \(reason.rawValue)")
                        reports.append(.init(id: p.id, title: p.track.title, outcome: "not submitted: unmatched (\(reason.rawValue)), submit-unmatched is off"))
                    }
                case let .retryLater(why):
                    try retry(p, reason: why)
                    reports.append(.init(id: p.id, title: p.track.title, outcome: "will retry: \(why)"))
                }
            } catch let e as SubmitError {
                switch e {
                case let .rejected(status, body):
                    let msg = "server rejected it (HTTP \(status)): \(body.prefix(200))"
                    try? finish(p.id, state: "failed", outcome: msg)
                    reports.append(.init(id: p.id, title: p.track.title, outcome: "FAILED permanently, kept in the queue table: \(msg)"))
                case let .rateLimited(after):
                    let wait = max(after ?? 0, config.backoff.first ?? 30)
                    pausedUntil = now().addingTimeInterval(wait)
                    try? retry(p, reason: "rate limited", minimumWait: wait)
                    reports.append(.init(id: p.id, title: p.track.title, outcome: "will retry: rate limited\(after.map { " (server asked for \(Int($0))s)" } ?? "")"))
                    haltPass = true
                case .unauthorized:
                    try? retry(p, reason: "token rejected")
                    reports.append(.init(id: p.id, title: p.track.title, outcome: "will retry: the server rejected the ListenBrainz token (401/403). Check MELODINIQ_LB_TOKEN or run `melodiniq-auth listenbrainz`"))
                    haltPass = true
                case let .transient(why):
                    try? retry(p, reason: "submit failed: \(why)")
                    reports.append(.init(id: p.id, title: p.track.title, outcome: "will retry: submit failed: \(why)"))
                }
            } catch {
                try? retry(p, reason: "submit failed: \(error)")
                reports.append(.init(id: p.id, title: p.track.title, outcome: "will retry: submit failed: \(error)"))
            }
        }
        return reports
    }

    private func submit(_ p: PendingListen, catalogID: String?, isrc: String?) async throws {
        var t = p.track
        if let catalogID { t.catalogID = catalogID }
        let body = try JSONSerialization.data(withJSONObject: ListenBrainzPayload.single(t, listenedAt: p.listenedAt, isrc: isrc), options: [.sortedKeys])
        try await submitter.submit(kind: "single", body: body)
    }

    /// Real-time and best effort: sends what is known now (an ISRC only if it resolves immediately). Never queued.
    public func playingNow(_ track: TrackInfo) async {
        var t = track
        var isrc: String?
        if case let .resolved(cid, i) = await resolver.resolve(track, listenedAt: now(), now: now()) { t.catalogID = cid; isrc = i }
        if let body = try? JSONSerialization.data(withJSONObject: ListenBrainzPayload.playingNow(t, isrc: isrc), options: [.sortedKeys]) {
            try? await submitter.submit(kind: "playing_now", body: body)
        }
    }
}

/// Prints what would be submitted. Nothing leaves the machine.
public struct DryRunSubmitter: Submitter {
    public init() {}
    public func submit(kind: String, body: Data) async throws {
        let obj = (try? JSONSerialization.jsonObject(with: body)) ?? [:]
        let pretty = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? body
        print("# [dry run] \(kind)\n" + String(decoding: pretty, as: UTF8.self))
    }
}
