import Foundation
import Tracker
import MusicUser

/// Permanent cache of library-play → catalog matches: `fingerprint → catalog_id, isrc`.
/// Only positive, unambiguous results are stored. Fingerprint = normalized title|artist|album|rounded duration.
public final class MatchCache: @unchecked Sendable {
    public struct Entry: Equatable { public var catalogID: String; public var isrc: String? }
    private let db: SQLiteDB

    init(db: SQLiteDB) throws {
        self.db = db
        try db.run("CREATE TABLE IF NOT EXISTS track_matches (fingerprint TEXT PRIMARY KEY, catalog_id TEXT NOT NULL, isrc TEXT, updated REAL NOT NULL)")
    }

    public static func fingerprint(_ t: TrackInfo) -> String {
        [LibraryIndex.normalize(t.title), LibraryIndex.normalize(t.artist ?? ""), LibraryIndex.normalize(t.album ?? ""),
         String(Int((t.durationSeconds ?? 0).rounded()))].joined(separator: "|")
    }

    public func get(_ t: TrackInfo) throws -> Entry? {
        guard let r = try db.rows("SELECT catalog_id, isrc FROM track_matches WHERE fingerprint = ?", [.text(Self.fingerprint(t))]).first,
              let id = r[0].string else { return nil }
        return Entry(catalogID: id, isrc: r[1].string)
    }

    public func put(_ t: TrackInfo, catalogID: String, isrc: String?, now: Date) throws {
        try db.run("INSERT OR REPLACE INTO track_matches (fingerprint, catalog_id, isrc, updated) VALUES (?, ?, ?, ?)",
                   [.text(Self.fingerprint(t)), .text(catalogID), isrc.map { .text($0) } ?? .null, .double(now.timeIntervalSince1970)])
    }
}

/// One SQLite file holds the persistent listen queue and the match cache. Create it once and hand it to both.
public final class PipelineStore: @unchecked Sendable {
    let db: SQLiteDB
    public let matchCache: MatchCache
    /// Stable per-install identity, created on first use and kept in this database (so a fresh install is a new device). Not a secret and
    /// not tied to hardware or the Apple ID; it only says which install produced a listen (docs/CROSS_DEVICE.md §1).
    public let deviceID: String

    public init(path: String) throws {
        db = try SQLiteDB(path: path)
        matchCache = try MatchCache(db: db)
        try db.run("CREATE TABLE IF NOT EXISTS store_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        if let existing = try db.rows("SELECT value FROM store_meta WHERE key = 'device_id'").first?[0].string {
            deviceID = existing
        } else {
            let fresh = UUID().uuidString
            try db.run("INSERT OR IGNORE INTO store_meta (key, value) VALUES ('device_id', ?)", [.text(fresh)])
            deviceID = try db.rows("SELECT value FROM store_meta WHERE key = 'device_id'").first?[0].string ?? fresh
        }
        try ScrobblePipeline.migrate(db, deviceID: deviceID)
    }
}
