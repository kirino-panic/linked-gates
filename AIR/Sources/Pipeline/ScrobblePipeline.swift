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
    public var identity: ListenIdentity
    public var listenedAt: Date
    public var track: TrackInfo
    public var played: Double
    public var attempts: Int
    /// The user chose "Send anyway" on a held listen: the other-scrobblers check no longer applies to it.
    public var approved = false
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
    public var uuid: UUID
    public var originDevice: String
    public var provenance: ListenProvenance
    public var timing: ListenTiming
    public var timingMethod: String?

    public init(id: Int64, listenedAt: Date, track: TrackInfo, state: String, outcome: String?,
                uuid: UUID = UUID(), originDevice: String = "", provenance: ListenProvenance = .live, timing: ListenTiming = .exact,
                timingMethod: String? = nil) {
        self.id = id; self.listenedAt = listenedAt; self.track = track; self.state = state; self.outcome = outcome
        self.uuid = uuid; self.originDevice = originDevice; self.provenance = provenance; self.timing = timing; self.timingMethod = timingMethod
    }
}

public struct PipelineConfig: Sendable {
    /// The user-facing toggle: submit listens whose ISRC can definitively not be found.
    public var submitUnmatched: Bool
    public var backoff: [TimeInterval]
    /// Check reconstructed listens against what other scrobblers sent (OtherScrobblers.swift).
    public var otherScrobblers: OtherScrobblersConfig
    public init(submitUnmatched: Bool = true, backoff: [TimeInterval] = [30, 120, 600, 3600], otherScrobblers: OtherScrobblersConfig = .off) {
        self.submitUnmatched = submitUnmatched; self.backoff = backoff; self.otherScrobblers = otherScrobblers
    }
}

/// Listens are enqueued the moment the tracker emits them (with their real `listened_at`), then enriched with catalog ID + ISRC
/// and submitted. The queue is persistent, so restarts and outages lose nothing.
public actor ScrobblePipeline {
    /// A listen claimed for sending but never finished (crash) becomes eligible again after this long.
    public static let claimTimeout: TimeInterval = 300

    let config: PipelineConfig
    private let resolver: TrackResolving
    private let submitter: Submitter
    private let db: SQLiteDB
    private let deviceID: String
    let now: @Sendable () -> Date
    /// Set by a 429: the server asked us to back off, so nothing is submitted (for any listen) until then.
    private var pausedUntil: Date?
    private var processing = false
    private var rerunRequested = false
    /// The other-scrobblers check: when a listen this device sent was last seen on the account, and the account name once known.
    var canaryConfirmedAt: Date?
    private var checkedUser: String?

    public init(config: PipelineConfig, resolver: TrackResolving, submitter: Submitter, store: PipelineStore,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.config = config; self.resolver = resolver; self.submitter = submitter; self.now = now
        db = store.db; deviceID = store.deviceID
    }

    static func migrate(_ db: SQLiteDB, deviceID: String) throws {
        try db.run("""
        CREATE TABLE IF NOT EXISTS pending_listens (
          id INTEGER PRIMARY KEY AUTOINCREMENT, listened_at REAL NOT NULL, track_json TEXT NOT NULL, played REAL NOT NULL,
          state TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, next_attempt REAL NOT NULL,
          outcome TEXT, created REAL NOT NULL, updated REAL NOT NULL)
        """)
        // Listen identity (docs/CROSS_DEVICE.md §1). Added in place so a queue that predates it keeps every row.
        let have = Set(try db.rows("PRAGMA table_info(pending_listens)").compactMap { $0[1].string })
        for (column, ddl) in [("uuid", "TEXT"), ("origin_device", "TEXT"), ("provenance", "TEXT NOT NULL DEFAULT 'live'"),
                              ("timing", "TEXT NOT NULL DEFAULT 'exact'"), ("timing_method", "TEXT"),
                              // What a listen was submitted with, so it can be recognised when it comes back from the server.
                              ("sent_isrc", "TEXT"), ("sent_catalog_id", "TEXT"),
                              ("approved", "INTEGER NOT NULL DEFAULT 0")] where !have.contains(column) {
            try db.run("ALTER TABLE pending_listens ADD COLUMN \(column) \(ddl)")
        }
        // Rows from before identity existed were all observed live by this install. The uuid is assigned once (WHERE uuid IS NULL), so a
        // second launch never rewrites it.
        for r in try db.rows("SELECT id FROM pending_listens WHERE uuid IS NULL") {
            guard let id = r[0].int64 else { continue }
            try db.run("UPDATE pending_listens SET uuid = ?, origin_device = ? WHERE id = ? AND uuid IS NULL", [.text(UUID().uuidString), .text(deviceID), .int(id)])
        }
        try db.run("CREATE UNIQUE INDEX IF NOT EXISTS pending_listens_uuid ON pending_listens (uuid)")
        // Listens sent before `sent_isrc` existed recorded the ISRC only in their outcome text ("submitted with ISRC <isrc>", 20 characters).
        try db.run("UPDATE pending_listens SET sent_isrc = substr(outcome, 21) WHERE sent_isrc IS NULL AND state = 'done' AND outcome LIKE 'submitted with ISRC %'")
        // Server listens that already covered a reconstructed listen: each covers at most one.
        try db.run("CREATE TABLE IF NOT EXISTS other_scrobbler_claims (server_key TEXT PRIMARY KEY, listen_id INTEGER NOT NULL, claimed REAL NOT NULL)")
        // The last play-count snapshot (catch-up baseline). One row; only the latest is ever needed.
        try db.run("CREATE TABLE IF NOT EXISTS catchup_snapshot (id INTEGER PRIMARY KEY CHECK (id = 1), taken REAL NOT NULL, json TEXT NOT NULL)")
    }

    // MARK: queue

    /// Queue a listen. `uuid` is its global identity: enqueueing the same one twice keeps the first row (idempotent, so a repeated
    /// reconstruction cannot double a listen). Returns the row id (of the existing row when it was already queued).
    @discardableResult
    public func enqueue(track: TrackInfo, listenedAt: Date, played: Double, uuid: UUID = UUID(),
                        provenance: ListenProvenance = .live, timing: ListenTiming = .exact, timingMethod: String? = nil) throws -> Int64 {
        try insert(track: track, listenedAt: listenedAt, played: played, uuid: uuid, provenance: provenance, timing: timing, timingMethod: timingMethod).id
    }

    func insert(track: TrackInfo, listenedAt: Date, played: Double, uuid: UUID, provenance: ListenProvenance, timing: ListenTiming,
                timingMethod: String?) throws -> (id: Int64, inserted: Bool) {
        let json = String(decoding: try JSONEncoder().encode(track), as: UTF8.self)
        let t = now().timeIntervalSince1970
        let changed = try db.changes("""
        INSERT OR IGNORE INTO pending_listens (listened_at, track_json, played, next_attempt, created, updated, uuid, origin_device, provenance, timing, timing_method)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, [.double(listenedAt.timeIntervalSince1970), .text(json), .double(played), .double(t), .double(t), .double(t),
              .text(uuid.uuidString), .text(deviceID), .text(provenance.rawValue), .text(timing.rawValue), timingMethod.map { .text($0) } ?? .null])
        // Look the row up by uuid rather than trusting last_insert_rowid: after an ignored duplicate that would be a stale id.
        let id = try db.rows("SELECT id FROM pending_listens WHERE uuid = ?", [.text(uuid.uuidString)]).first?[0].int64 ?? 0
        return (id, changed == 1)
    }

    /// Listens this install observed live since `date`, for catch-up to subtract from a play-count diff.
    func liveListenFacts(since date: Date) throws -> [LiveListenFact] {
        try db.rows("SELECT track_json, listened_at FROM pending_listens WHERE provenance = 'live' AND listened_at > ?",
                    [.double(date.timeIntervalSince1970)]).compactMap { r in
            guard let j = r[0].string, let at = r[1].dbl, let track = try? JSONDecoder().decode(TrackInfo.self, from: Data(j.utf8)) else { return nil }
            return LiveListenFact(track: track, listenedAt: Date(timeIntervalSince1970: at))
        }
    }

    func loadCatchUpBaseline() throws -> PlayCountSnapshot? {
        guard let j = try db.rows("SELECT json FROM catchup_snapshot WHERE id = 1").first?[0].string else { return nil }
        return try? JSONDecoder().decode(PlayCountSnapshot.self, from: Data(j.utf8))
    }

    func saveCatchUpBaseline(_ s: PlayCountSnapshot) throws {
        let json = String(decoding: try JSONEncoder().encode(s), as: UTF8.self)
        try db.run("INSERT OR REPLACE INTO catchup_snapshot (id, taken, json) VALUES (1, ?, ?)", [.double(s.takenAt.timeIntervalSince1970), .text(json)])
    }

    public func counts() throws -> (pending: Int, done: Int, skipped: Int, failed: Int) {
        let rows = try db.rows("SELECT state, COUNT(*) FROM pending_listens GROUP BY state")
        func n(_ s: String) -> Int { Int(rows.first { $0[0].string == s }?[1].int64 ?? 0) }
        return (n("pending"), n("done"), n("skipped"), n("failed"))
    }

    /// Newest first.
    public func recentListens(limit: Int = 50) throws -> [ListenRecord] {
        try db.rows("SELECT id, listened_at, track_json, state, outcome, uuid, origin_device, provenance, timing, timing_method FROM pending_listens ORDER BY id DESC LIMIT ?",
                    [.int(Int64(limit))]).compactMap { r in
            guard let id = r[0].int64, let at = r[1].dbl, let j = r[2].string, let state = r[3].string,
                  let track = try? JSONDecoder().decode(TrackInfo.self, from: Data(j.utf8)) else { return nil }
            let who = Self.identity(r[5...9])
            return ListenRecord(id: id, listenedAt: Date(timeIntervalSince1970: at), track: track, state: state, outcome: r[4].string,
                                uuid: who.uuid, originDevice: who.originDevice, provenance: who.provenance, timing: who.timing, timingMethod: who.timingMethod)
        }
    }

    /// Make every waiting listen due now. Called when the engine (re)starts, e.g. right after the user added a server, so listens that were
    /// backing off don't wait out the rest of an hour-long delay.
    /// Held listens are looked at again too: a restart usually means a setting changed (a username typed in), and one that still
    /// cannot be checked is simply held again.
    public func retryPendingNow() throws {
        try db.run("UPDATE pending_listens SET state = 'pending', next_attempt = ?, attempts = 0 WHERE state IN ('pending', 'held')", [.double(now().timeIntervalSince1970)])
    }

    /// Put a `failed`, `skipped` or `held` listen back in the queue (e.g. the user fixed the server, or turned "submit unmatched" on).
    /// For a held listen, or one dropped as already scrobbled, this is the user's "Send anyway": it skips the other-scrobblers check.
    @discardableResult
    public func requeue(id: Int64) throws -> Bool {
        try db.changes("""
        UPDATE pending_listens SET state = 'pending', attempts = 0, next_attempt = ?, updated = ?,
          approved = CASE WHEN state = 'held' OR outcome LIKE 'covered:%' THEN 1 ELSE approved END
        WHERE id = ? AND state IN ('failed', 'skipped', 'held')
        """,
                       [.double(now().timeIntervalSince1970), .double(now().timeIntervalSince1970), .int(id)]) == 1
    }

    func due() throws -> [PendingListen] {
        let t = now().timeIntervalSince1970
        return try db.rows("""
                    SELECT id, listened_at, track_json, played, attempts, uuid, origin_device, provenance, timing, timing_method, approved FROM pending_listens
                    WHERE (state = 'pending' AND next_attempt <= ?) OR (state = 'sending' AND updated < ?)
                    ORDER BY listened_at
                    """, [.double(t), .double(t - Self.claimTimeout)]).compactMap { r in
            guard let id = r[0].int64, let at = r[1].dbl, let j = r[2].string, let played = r[3].dbl, let att = r[4].int64,
                  let track = try? JSONDecoder().decode(TrackInfo.self, from: Data(j.utf8)) else { return nil }
            return PendingListen(id: id, identity: Self.identity(r[5...9]), listenedAt: Date(timeIntervalSince1970: at), track: track, played: played,
                                 attempts: Int(att), approved: (r[10].int64 ?? 0) != 0)
        }
    }

    /// Columns in the order uuid, origin_device, provenance, timing, timing_method. The migration fills every row, so the fallbacks
    /// only cover a row written by something else.
    private static func identity(_ c: ArraySlice<SQLValue>) -> ListenIdentity {
        let v = Array(c)
        return ListenIdentity(uuid: v[0].string.flatMap(UUID.init(uuidString:)) ?? UUID(), originDevice: v[1].string ?? "",
                              provenance: v[2].string.flatMap(ListenProvenance.init(rawValue:)) ?? .live,
                              timing: v[3].string.flatMap(ListenTiming.init(rawValue:)) ?? .exact, timingMethod: v[4].string)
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

    private func finishSent(_ id: Int64, outcome: String, isrc: String?, catalogID: String?) throws {
        try db.run("UPDATE pending_listens SET state = 'done', outcome = ?, sent_isrc = ?, sent_catalog_id = ?, updated = ? WHERE id = ?",
                   [.text(outcome), isrc.map { .text($0) } ?? .null, catalogID.map { .text($0) } ?? .null, .double(now().timeIntervalSince1970), .int(id)])
    }

    /// `prefix` "retry: " is a failure being retried; "waiting: " is a listen that is fine but not ready to be sent (the UI tells them apart).
    private func retry(_ p: PendingListen, reason: String, minimumWait: TimeInterval? = nil, prefix: String = "retry: ") throws {
        let wait = max(config.backoff[min(p.attempts, config.backoff.count - 1)], minimumWait ?? 0)
        try db.run("UPDATE pending_listens SET state = 'pending', attempts = attempts + 1, next_attempt = ?, outcome = ?, updated = ? WHERE id = ?",
                   [.double(now().timeIntervalSince1970 + wait), .text(prefix + reason), .double(now().timeIntervalSince1970), .int(p.id)])
    }

    // MARK: other scrobblers (OtherScrobblers.swift)

    func checkUser(_ account: ListenAccount) async throws -> String? {
        if let checkedUser { return checkedUser }
        checkedUser = try await account.user()
        return checkedUser
    }

    /// This device's submitted listens with `listened_at` in `window`.
    func sentListens(around window: ClosedRange<Int>) throws -> [SentListen] {
        try db.rows("SELECT uuid, listened_at, sent_isrc, sent_catalog_id FROM pending_listens WHERE state = 'done' AND listened_at BETWEEN ? AND ?",
                    [.double(Double(window.lowerBound - OtherScrobblerMatch.sameTime)), .double(Double(window.upperBound + OtherScrobblerMatch.sameTime))]).compactMap(Self.sent)
    }

    /// The newest live listen this device submitted before `date` that carries an ID: what the canary looks for on the server.
    func canaryReference(sentBefore date: Date) throws -> SentListen? {
        try db.rows("""
        SELECT uuid, listened_at, sent_isrc, sent_catalog_id FROM pending_listens
        WHERE state = 'done' AND provenance = 'live' AND updated < ? AND (sent_isrc IS NOT NULL OR sent_catalog_id IS NOT NULL)
        ORDER BY listened_at DESC LIMIT 1
        """, [.double(date.timeIntervalSince1970)]).first.flatMap(Self.sent)
    }

    private static func sent(_ r: [SQLValue]) -> SentListen? {
        guard let u = r[0].string.flatMap(UUID.init(uuidString:)), let at = r[1].dbl else { return nil }
        return SentListen(uuid: u, listenedAt: Int(at.rounded()), isrc: r[2].string, catalogID: r[3].string)
    }

    func claimedServerListens() throws -> Set<String> {
        Set(try db.rows("SELECT server_key FROM other_scrobbler_claims").compactMap { $0[0].string })
    }

    func claimServerListen(_ key: String, for id: Int64) throws {
        try db.run("INSERT OR IGNORE INTO other_scrobbler_claims (server_key, listen_id, claimed) VALUES (?, ?, ?)",
                   [.text(key), .int(id), .double(now().timeIntervalSince1970)])
    }

    /// Runs the other-scrobblers check on a resolved listen. Returns the report when the listen must not be submitted now.
    private func gate(_ p: PendingListen, isrc: String?, catalogID: String?) async throws -> ProcessReport? {
        switch await otherScrobblerVerdict(p, isrc: isrc, catalogID: catalogID) {
        case .submit: return nil
        case let .covered(why):
            try finish(p.id, state: "skipped", outcome: "covered: " + why)
            return .init(id: p.id, title: p.track.title, outcome: "not submitted: \(why)")
        case let .wait(why, until):
            try retry(p, reason: why, minimumWait: until.map { $0.timeIntervalSince(now()) }, prefix: "waiting: ")
            return .init(id: p.id, title: p.track.title, outcome: "waiting: \(why)")
        case let .hold(why):
            try finish(p.id, state: "held", outcome: "held: " + why)
            return .init(id: p.id, title: p.track.title, outcome: "held for review: \(why)")
        }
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
                    if let r = try await gate(p, isrc: isrc, catalogID: cid) { reports.append(r); continue }
                    try await submit(p, catalogID: cid, isrc: isrc)
                    try finishSent(p.id, outcome: "submitted with ISRC \(isrc)", isrc: isrc, catalogID: cid)
                    reports.append(.init(id: p.id, title: p.track.title, outcome: "submitted (ISRC \(isrc))"))
                case let .unmatched(reason, cid):
                    if config.submitUnmatched {
                        if let r = try await gate(p, isrc: nil, catalogID: cid ?? p.track.catalogID) { reports.append(r); continue }
                        try await submit(p, catalogID: cid, isrc: nil)
                        try finishSent(p.id, outcome: "submitted unmatched: \(reason.rawValue)", isrc: nil, catalogID: cid ?? p.track.catalogID)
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
        // A failed lookup throws, so the listen stays queued: the server has no edit endpoint to add these later.
        let release = try await releaseIDs(t.catalogID)
        let body = try JSONSerialization.data(withJSONObject: ListenBrainzPayload.single(t, listenedAt: p.listenedAt, isrc: isrc, release: release, identity: p.identity), options: [.sortedKeys])
        try await submitter.submit(kind: "single", body: body)
    }

    private func releaseIDs(_ catalogID: String?) async throws -> ReleaseIDs? {
        guard let catalogID, let song = try await resolver.catalogSong(catalogID) else { return nil }
        return ReleaseIDs(albumID: song.albumID, upc: song.upc, artistIDs: song.artistIDs, songURL: song.url)
    }

    /// Real-time and best effort: sends what is known now (an ISRC only if it resolves immediately). Never queued.
    public func playingNow(_ track: TrackInfo) async {
        var t = track
        var isrc: String?
        if case let .resolved(cid, i) = await resolver.resolve(track, listenedAt: now(), now: now()) { t.catalogID = cid; isrc = i }
        let release = (try? await releaseIDs(t.catalogID)) ?? nil
        if let body = try? JSONSerialization.data(withJSONObject: ListenBrainzPayload.playingNow(t, isrc: isrc, release: release), options: [.sortedKeys]) {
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
