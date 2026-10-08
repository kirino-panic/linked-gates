import Foundation

/// One entry of the signed-in user's Apple Music library (`/v1/me/library/songs?include=catalog`).
public struct LibrarySong: Equatable, Codable {
    public var libraryID: String          // "i.xxxx"
    public var catalogID: String?         // playParams.catalogId, nil if Apple has no catalog link
    public var isrc: String?              // from the included catalog relationship, when present
    public var name: String
    public var artist: String
    public var album: String
    public var durationMs: Int?

    public init(libraryID: String, catalogID: String?, isrc: String?, name: String, artist: String, album: String, durationMs: Int?) {
        self.libraryID = libraryID; self.catalogID = catalogID; self.isrc = isrc
        self.name = name; self.artist = artist; self.album = album; self.durationMs = durationMs
    }
}

public enum LibraryMatch: Equatable {
    /// Every library entry that fits points at the same catalog song.
    case match(catalogID: String, isrc: String?)
    /// Entries fit but disagree (different catalog IDs, or some unlinked): refuse rather than guess.
    case ambiguous(catalogIDs: [String])
    /// Fits only entries Apple has not linked to a catalog song.
    case notCatalogLinked
    case notFound
}

/// Exact-field lookup of a playing track within the user's own library.
/// Not a catalog search: the candidate set is the user's library, and the answer is returned only when it is unambiguous.
public struct LibraryIndex {
    public static let durationToleranceSeconds = 1.5

    private var byKey: [String: [LibrarySong]] = [:]
    public private(set) var count = 0

    public init(songs: [LibrarySong]) {
        for s in songs { byKey[Self.key(s.name, s.artist), default: []].append(s) }
        count = songs.count
    }

    public static func normalize(_ s: String) -> String {
        var t = s.precomposedStringWithCompatibilityMapping.lowercased()
        for (a, b) in [("\u{2018}", "'"), ("\u{2019}", "'"), ("\u{201C}", "\""), ("\u{201D}", "\"")] { t = t.replacingOccurrences(of: a, with: b) }
        return t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func key(_ title: String, _ artist: String) -> String { normalize(title) + "\u{1}" + normalize(artist) }

    /// - Parameters: `album` and `durationSeconds` are matched only when provided.
    public func match(title: String, artist: String, album: String?, durationSeconds: Double?) -> LibraryMatch {
        let candidates = (byKey[Self.key(title, artist)] ?? []).filter { s in
            if let album, !album.isEmpty, Self.normalize(album) != Self.normalize(s.album) { return false }
            if let d = durationSeconds, let ms = s.durationMs, abs(Double(ms) / 1000 - d) > Self.durationToleranceSeconds { return false }
            return true
        }
        guard !candidates.isEmpty else { return .notFound }
        let linked = Set(candidates.compactMap(\.catalogID))
        if linked.isEmpty { return .notCatalogLinked }
        if linked.count > 1 || candidates.contains(where: { $0.catalogID == nil }) { return .ambiguous(catalogIDs: linked.sorted()) }
        let id = linked.first!
        return .match(catalogID: id, isrc: candidates.compactMap(\.isrc).first)
    }

    public static func parse(pages: [Data]) -> [LibrarySong] {
        pages.flatMap { page -> [LibrarySong] in
            guard let obj = try? JSONSerialization.jsonObject(with: page) as? [String: Any],
                  let data = obj["data"] as? [[String: Any]] else { return [] }
            return data.compactMap { item in
                guard let id = item["id"] as? String, let a = item["attributes"] as? [String: Any],
                      let name = a["name"] as? String else { return nil }
                let pp = a["playParams"] as? [String: Any]
                let cat = ((item["relationships"] as? [String: Any])?["catalog"] as? [String: Any])?["data"] as? [[String: Any]]
                let linkedID = (pp?["catalogId"] as? String) ?? (cat?.first?["id"] as? String)
                return LibrarySong(libraryID: id, catalogID: linkedID,
                                   isrc: (cat?.first?["attributes"] as? [String: Any])?["isrc"] as? String,
                                   name: name, artist: a["artistName"] as? String ?? "", album: a["albumName"] as? String ?? "",
                                   durationMs: (a["durationInMillis"] as? NSNumber)?.intValue)
            }
        }
    }
}
