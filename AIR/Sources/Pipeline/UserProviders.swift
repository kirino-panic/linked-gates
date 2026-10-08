import Foundation
import MusicUser

/// Library index backed by the Apple Music API with an on-disk copy, so a restart doesn't re-fetch thousands of songs.
public actor UserLibraryProvider: LibraryProviding {
    private struct Stored: Codable { var fetchedAt: Double; var songs: [LibrarySong] }

    private let api: AppleMusicUserAPI
    private let path: String
    private let maxAge: TimeInterval
    private let minRefreshInterval: TimeInterval
    private let now: @Sendable () -> Date
    private var cached: (index: LibraryIndex, fetchedAt: Date)?

    public init(api: AppleMusicUserAPI, path: String, maxAge: TimeInterval = 24 * 3600, minRefreshInterval: TimeInterval = 10 * 60,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.api = api; self.path = path; self.maxAge = maxAge; self.minRefreshInterval = minRefreshInterval; self.now = now
    }

    public func index() async throws -> LibraryIndex {
        if let c = cached, now().timeIntervalSince(c.fetchedAt) < maxAge { return c.index }
        if let data = FileManager.default.contents(atPath: path), let s = try? JSONDecoder().decode(Stored.self, from: data),
           now().timeIntervalSince1970 - s.fetchedAt < maxAge {
            let idx = LibraryIndex(songs: s.songs)
            cached = (idx, Date(timeIntervalSince1970: s.fetchedAt))
            return idx
        }
        return try await fetch()
    }

    public func refresh() async throws -> LibraryIndex? {
        if let c = cached, now().timeIntervalSince(c.fetchedAt) < minRefreshInterval { return nil }
        return try await fetch()
    }

    private func fetch() async throws -> LibraryIndex {
        let pages = try await api.getPages("/v1/me/library/songs",
                                           query: [URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "include", value: "catalog")],
                                           maxPages: 2000)
        let songs = LibraryIndex.parse(pages: pages)
        let t = now()
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? JSONEncoder().encode(Stored(fetchedAt: t.timeIntervalSince1970, songs: songs)).write(to: URL(fileURLWithPath: path), options: .atomic)
        let idx = LibraryIndex(songs: songs)
        cached = (idx, t)
        return idx
    }
}

/// Stand-in when the user is not signed in: an empty library, so library-view plays end up "not in library"
/// (and then follow the unmatched toggle) instead of waiting forever.
public struct EmptyLibraryProvider: LibraryProviding {
    public init() {}
    public func index() async throws -> LibraryIndex { LibraryIndex(songs: []) }
    public func refresh() async throws -> LibraryIndex? { nil }
}

public struct UserHistoryProvider: HistoryProviding {
    private let api: AppleMusicUserAPI
    public init(api: AppleMusicUserAPI) { self.api = api }

    public func recentCatalogIDs() async throws -> [String] {
        let data = try await api.get("/v1/me/recent/played/tracks", query: [URLQueryItem(name: "limit", value: "10"),
                                                                              URLQueryItem(name: "types", value: "songs,library-songs")])
        let items = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            if item["type"] as? String == "songs" { return item["id"] as? String }
            return ((item["attributes"] as? [String: Any])?["playParams"] as? [String: Any])?["catalogId"] as? String
        }
    }
}
