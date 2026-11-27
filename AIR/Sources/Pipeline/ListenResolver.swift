import Foundation
import Tracker
import ISRCResolver
import MusicUser

public enum UnmatchedReason: String, Equatable, Sendable {
    case noCatalogLink   // library entry exists but Apple has no catalog song for it (uploads, unmatched files)
    case ambiguous       // several library entries fit and the history tiebreak did not settle it
    case notInLibrary    // nothing in the library fits (local file, or an index that never caught up)
    case noISRC          // catalog song exists but carries no ISRC
}

public enum Resolution: Equatable, Sendable {
    case resolved(catalogID: String, isrc: String)
    /// Definitive: more waiting will not help. `catalogID` is kept for `apple_music_id` when known.
    case unmatched(UnmatchedReason, catalogID: String?)
    /// Transient (network, auth, rate limit, sign-in, grace period): keep the listen queued.
    case retryLater(String)
}

public protocol TrackResolving: Sendable {
    func resolve(_ track: TrackInfo, listenedAt: Date, now: Date) async -> Resolution
    /// Album, UPC and artist IDs for an already-identified catalog song. Throws on a transient failure.
    func catalogSong(_ catalogID: String) async throws -> CatalogSong?
}

public extension TrackResolving {
    func catalogSong(_ catalogID: String) async throws -> CatalogSong? { nil }
}

public protocol ISRCLookup: Sendable {
    func resolveISRC(_ catalogID: String) async throws -> String?
    func catalogSong(_ catalogID: String) async throws -> CatalogSong?
}
public extension ISRCLookup {
    /// For lookups that only know ISRCs.
    func catalogSong(_ catalogID: String) async throws -> CatalogSong? { nil }
}
extension ISRCResolver: ISRCLookup {}

public protocol LibraryProviding: Sendable {
    func index() async throws -> LibraryIndex
    /// Re-fetch the library; nil when throttled (refreshed too recently).
    func refresh() async throws -> LibraryIndex?
}

public protocol HistoryProviding: Sendable {
    /// Catalog IDs of recently played tracks, most recent first.
    func recentCatalogIDs() async throws -> [String]
}

/// catalog ID (exact) → library index (unambiguous, user's own library) → history tiebreak → unmatched.
/// Never searches the catalog.
public final class ListenResolver: TrackResolving, @unchecked Sendable {
    /// A song just added to the library may not appear in the API for a while; wait this long before calling it "not in library".
    public static let newSongGrace: TimeInterval = 15 * 60

    private let isrc: ISRCLookup
    private let library: LibraryProviding
    private let history: HistoryProviding?
    private let cache: MatchCache

    public init(isrc: ISRCLookup, library: LibraryProviding, history: HistoryProviding?, store: PipelineStore) {
        self.isrc = isrc; self.library = library; self.history = history; self.cache = store.matchCache
    }

    public func resolve(_ track: TrackInfo, listenedAt: Date, now: Date) async -> Resolution {
        do {
            if let cid = track.catalogID { return try await finish(cid, known: nil) }   // catalog context: exact

            if let hit = try cache.get(track) { return try await finish(hit.catalogID, known: hit.isrc) }

            var index = try await library.index()
            var m = index.match(title: track.title, artist: track.artist ?? "", album: track.album, durationSeconds: track.durationSeconds)
            if m == .notFound, let fresh = try await library.refresh() { index = fresh; m = index.match(title: track.title, artist: track.artist ?? "", album: track.album, durationSeconds: track.durationSeconds) }

            switch m {
            case let .match(cid, inline):
                let r = try await finish(cid, known: inline)
                if case .resolved(_, let i) = r { try cache.put(track, catalogID: cid, isrc: i, now: now) }
                return r
            case let .ambiguous(cids):
                guard let history, let recent = try? await history.recentCatalogIDs() else { return .unmatched(.ambiguous, catalogID: nil) }
                let hits = Set(recent.filter { cids.contains($0) })
                guard hits.count == 1, let cid = hits.first else { return .unmatched(.ambiguous, catalogID: nil) }
                return try await finish(cid, known: nil)   // not cached: a tiebreak is evidence for this play only
            case .notCatalogLinked:
                return .unmatched(.noCatalogLink, catalogID: nil)
            case .notFound:
                return now.timeIntervalSince(listenedAt) < Self.newSongGrace
                    ? .retryLater("not in library index yet")
                    : .unmatched(.notInLibrary, catalogID: nil)
            }
        } catch MusicUserError.noUserToken {
            return .retryLater("not signed in to Apple Music")
        } catch {
            return .retryLater("\(error)")
        }
    }

    public func catalogSong(_ catalogID: String) async throws -> CatalogSong? { try await isrc.catalogSong(catalogID) }

    private func finish(_ cid: String, known: String?) async throws -> Resolution {
        if let known { return .resolved(catalogID: cid, isrc: known) }
        guard let i = try await isrc.resolveISRC(cid) else { return .unmatched(.noISRC, catalogID: cid) }
        return .resolved(catalogID: cid, isrc: i)
    }
}
