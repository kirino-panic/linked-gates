import Foundation
import Tracker

// "Improve compatibility with other scrobblers" (docs/CROSS_DEVICE.md §9.5, decisions 31 and 32).
//
// A reconstructed (catch-up) listen may be a play that another scrobbler already sent: the owner's Windows wrapper and other Melodiniq
// devices raise the same synced library play counts. Before such a listen is submitted, the account's listens are read back and the
// candidate is dropped if one of them is the same recording at about the same time. Matching is on exact IDs only (ISRC, Apple catalog
// ID), never title or artist: transformers downstream rewrite text (FINDINGS "ListenBrainz read-back through Multi-Scrobbler").
// It errs towards losing a play over duplicating one: anything that cannot be checked waits or is held for the user, never guessed.

/// Reads an account's listens back. `ListenBrainzSubmitter` is the real one.
public protocol ListenReading: Sendable {
    /// Newest first, at most `count`, none later than `maxTimestamp`.
    func listens(user: String, maxTimestamp: Int, count: Int) async throws -> [RemoteListen]
}

extension ListenBrainzSubmitter: ListenReading {
    public func listens(user: String, maxTimestamp: Int, count: Int) async throws -> [RemoteListen] {
        try await recentListens(user: user, count: count, maxTimestamp: maxTimestamp)
    }
}

/// The account to check against, and how to learn its name (from the server token by default, or typed in under Advanced).
public struct ListenAccount: Sendable {
    public var reader: ListenReading
    /// Nil when the name cannot be found (e.g. the server's validate-token gives none).
    public var user: @Sendable () async throws -> String?
    public init(reader: ListenReading, user: @escaping @Sendable () async throws -> String?) { self.reader = reader; self.user = user }
}

public struct OtherScrobblersConfig: Sendable {
    /// The setting. Off means reconstructed listens are submitted as catch-up made them (the behaviour before this check existed).
    public var enabled: Bool
    /// Nil: enabled, but nothing to read (no server and no username), so every candidate is held.
    public var account: ListenAccount?
    /// A candidate is not checked until this long after its estimated end, so the other scrobbler's listen has time to arrive.
    /// Also the minimum age of the canary listen. The app takes it from a setting (5 minutes unless changed): the owner reports
    /// Multi-Scrobbler forwards almost at once, and an outage is covered by the canary, not by this wait.
    public var hold: TimeInterval
    /// Added to each side of the match window, on top of the song's duration (the estimate can be off by about one play).
    public var slack: TimeInterval
    /// How long a successful read-path check (the canary) is trusted before it is repeated.
    public var canaryLifetime: TimeInterval

    public init(enabled: Bool, account: ListenAccount? = nil, hold: TimeInterval = 300, slack: TimeInterval = 60, canaryLifetime: TimeInterval = 600) {
        self.enabled = enabled; self.account = account; self.hold = hold; self.slack = slack; self.canaryLifetime = canaryLifetime
    }

    public static let off = OtherScrobblersConfig(enabled: false)
}

/// A listen this device already sent, as far as matching needs it. The server does not reliably keep our `melodiniq_*` keys
/// (Multi-Scrobbler drops them), so our own listens are recognised by time and ID instead.
struct SentListen: Equatable, Sendable {
    var uuid: UUID
    var listenedAt: Int
    var isrc: String?
    var catalogID: String?
}

/// Pure matching. Reads no clock and does no I/O.
enum OtherScrobblerMatch {
    /// Server and client both round `listened_at` to whole seconds; allow a little for any client that truncates instead.
    static let sameTime = 2

    struct IDs: Equatable { var isrc: String?; var catalogID: String? }

    static func ids(_ l: RemoteListen) -> IDs {
        let isrc = l.additionalInfo["isrc"].map(normalizeISRC).flatMap { $0.isEmpty ? nil : $0 }
        return IDs(isrc: isrc, catalogID: l.additionalInfo["apple_music_id"] ?? l.additionalInfo["origin_url"].flatMap(appleCatalogID))
    }

    static func normalizeISRC(_ s: String) -> String { s.replacingOccurrences(of: "-", with: "").uppercased() }

    /// `https://music.apple.com/song/<id>` or `https://music.apple.com/<cc>/song/<name>/<id>`. Album links (`?i=` track) also carry it.
    static func appleCatalogID(_ url: String) -> String? {
        guard let c = URLComponents(string: url), c.host?.lowercased() == "music.apple.com" else { return nil }
        if let i = c.queryItems?.first(where: { $0.name == "i" })?.value, i.allSatisfy(\.isNumber) { return i }
        let parts = c.path.split(separator: "/").map(String.init)
        guard parts.contains("song"), let last = parts.last, !last.isEmpty, last.allSatisfy(\.isNumber) else { return nil }
        return last
    }

    static func sameRecording(_ a: IDs, isrc: String?, catalogID: String?) -> Bool {
        if let x = a.isrc, let y = isrc.map(normalizeISRC), x == y { return true }
        if let x = a.catalogID, let y = catalogID, x == y { return true }
        return false
    }

    /// One server listen's identity for one-to-one matching: once it has covered a candidate it cannot cover another.
    static func key(_ l: RemoteListen) -> String {
        let i = ids(l)
        return "\(l.listenedAt)|" + (l.recordingMSID ?? i.isrc ?? i.catalogID ?? l.trackName)
    }

    /// The server listen that covers this candidate, if any. `window` is the inclusive range of `listened_at` to accept.
    static func covering(isrc: String?, catalogID: String?, window: ClosedRange<Int>, in listens: [RemoteListen],
                         sent: [SentListen], claimed: Set<String>) -> RemoteListen? {
        listens
            .filter { window.contains($0.listenedAt) && !claimed.contains(key($0)) }
            .filter { sameRecording(ids($0), isrc: isrc, catalogID: catalogID) }
            .filter { !isOurs($0, sent: sent) }
            .min { abs($0.listenedAt - window.mid) < abs($1.listenedAt - window.mid) }
    }

    /// One of this device's own submissions coming back: it is not another scrobbler.
    static func isOurs(_ l: RemoteListen, sent: [SentListen]) -> Bool {
        if let id = l.additionalInfo["melodiniq_listen_id"].flatMap(UUID.init(uuidString:)), sent.contains(where: { $0.uuid == id }) { return true }
        let i = ids(l)
        return sent.contains { s in abs(s.listenedAt - l.listenedAt) <= sameTime && sameRecording(i, isrc: s.isrc, catalogID: s.catalogID) }
    }

    /// The canary: is this listen, which this device sent, visible on the server?
    static func isVisible(_ s: SentListen, in listens: [RemoteListen]) -> Bool {
        listens.contains { abs($0.listenedAt - s.listenedAt) <= sameTime && sameRecording(ids($0), isrc: s.isrc, catalogID: s.catalogID) }
    }
}

private extension ClosedRange where Bound == Int {
    var mid: Int { lowerBound + (upperBound - lowerBound) / 2 }
}

/// What the check decided for one reconstructed listen.
enum OtherScrobblerVerdict: Equatable {
    /// Not covered (or not subject to the check): submit it.
    case submit
    /// Another scrobbler already sent this play.
    case covered(String)
    /// Cannot be decided yet; ask again later (hold time, a read that failed, the canary not confirmed yet).
    case wait(String, until: Date?)
    /// Cannot be checked at all; the user decides ("Send anyway").
    case hold(String)
}

extension ScrobblePipeline {
    func otherScrobblerVerdict(_ p: PendingListen, isrc: String?, catalogID: String?) async -> OtherScrobblerVerdict {
        let cfg = config.otherScrobblers
        guard cfg.enabled, p.identity.provenance == .reconstructed, !p.approved else { return .submit }
        let duration = p.track.durationSeconds ?? 0
        let start = Int(p.listenedAt.timeIntervalSince1970.rounded())
        let ready = p.listenedAt.addingTimeInterval(duration + cfg.hold)
        if now() < ready { return .wait("giving other scrobblers time to send this play", until: ready) }
        guard let account = cfg.account else { return .hold("no account to check other scrobblers against") }

        let user: String
        do {
            guard let u = try await checkUser(account) else { return .hold("couldn't work out the ListenBrainz username") }
            user = u
        } catch { return readFailure(error) }

        if let failure = await confirmCanary(account, user: user, hold: cfg.hold, lifetime: cfg.canaryLifetime) { return failure }

        let reach = Int((duration + cfg.slack).rounded(.up))
        let listens: [RemoteListen]
        do { listens = try await account.reader.listens(user: user, maxTimestamp: start + reach, count: 100) }
        catch { return readFailure(error) }

        let window = (start - reach)...(start + reach)
        let sent = (try? sentListens(around: window)) ?? []
        let claimed = (try? claimedServerListens()) ?? []
        if let hit = OtherScrobblerMatch.covering(isrc: isrc, catalogID: catalogID, window: window, in: listens, sent: sent, claimed: claimed) {
            try? claimServerListen(OtherScrobblerMatch.key(hit), for: p.id)
            let by = hit.additionalInfo["submission_client"] ?? hit.additionalInfo["music_service_name"] ?? "another scrobbler"
            return .covered("already scrobbled by \(by) at \(hit.listenedAt)")
        }
        // Not finding a listen only proves something when there was a key to find it by. The other scrobbler may know only the ISRC.
        guard isrc != nil else { return .hold("no ISRC to check other scrobblers with") }
        return .submit
    }

    /// A server that answers but refuses the read (404 on a server without the listens endpoint, a wrong username) needs the user;
    /// anything else may fix itself.
    private func readFailure(_ error: Error) -> OtherScrobblerVerdict {
        switch error {
        case SubmitError.rejected(let status, _): return .hold("couldn't read listens from this server (HTTP \(status))")
        case SubmitError.rateLimited(let after): return .wait("rate limited while checking other scrobblers", until: after.map { now().addingTimeInterval($0) })
        default: return .wait("couldn't check other scrobblers: \(error.localizedDescription)", until: nil)
        }
    }

    /// Fail closed: "not covered" is only believed once a listen this device sent is visible on the account. Without that, a wrong
    /// username or broken forwarding would read as "nobody scrobbled this" and every candidate would become a duplicate.
    private func confirmCanary(_ account: ListenAccount, user: String, hold: TimeInterval, lifetime: TimeInterval) async -> OtherScrobblerVerdict? {
        if let ok = canaryConfirmedAt, now().timeIntervalSince(ok) < lifetime { return nil }
        guard let reference = try? canaryReference(sentBefore: now().addingTimeInterval(-hold)) else {
            return .wait("waiting for a listen to confirm the account can be read", until: nil)
        }
        do {
            let listens = try await account.reader.listens(user: user, maxTimestamp: reference.listenedAt + OtherScrobblerMatch.sameTime, count: 10)
            guard OtherScrobblerMatch.isVisible(reference, in: listens) else {
                return .wait("listens sent from this device aren't visible on \(user) yet", until: nil)
            }
        } catch { return readFailure(error) }
        canaryConfirmedAt = now()
        return nil
    }
}
