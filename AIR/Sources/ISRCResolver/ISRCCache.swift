import Foundation
import SQLite3

/// SQLite cache: `catalog_id → isrc, album/UPC/artist IDs, fetched_at`. `isrc` is NULL for a cached "no ISRC / not found".
/// Not thread-safe by itself; `ISRCResolver` (an actor) owns it.
final class ISRCCache {
    /// `complete` is false for a row written before album and artist IDs, or the song URL, were stored: it needs fetching again.
    struct Entry { var song: CatalogSong; var complete: Bool; var fetchedAt: Date }

    private var db: OpaquePointer?
    /// Bump when `CatalogSong` gains a field, so older rows are fetched again. A column rather than "is the field nil", because Apple may
    /// simply not have a value. 2 = song URL.
    private static let songVersion: Int32 = 2
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `path` may be ":memory:". Parent directories are created.
    init(path: String) throws {
        if path != ":memory:" {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
        }
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw ISRCError.cache(Self.message(db)) }
        try exec("CREATE TABLE IF NOT EXISTS catalog_isrc (catalog_id TEXT PRIMARY KEY, isrc TEXT, fetched_at REAL NOT NULL)")
        // Added in place, so ISRCs cached by earlier versions are kept.
        if !hasColumn("song_json") { try exec("ALTER TABLE catalog_isrc ADD COLUMN song_json TEXT") }
        if !hasColumn("song_version") { try exec("ALTER TABLE catalog_isrc ADD COLUMN song_version INTEGER NOT NULL DEFAULT 1") }
    }

    private func hasColumn(_ name: String) -> Bool {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        return sqlite3_prepare_v2(db, "SELECT \(name) FROM catalog_isrc LIMIT 0", -1, &st, nil) == SQLITE_OK
    }

    deinit { sqlite3_close(db) }

    private static func message(_ db: OpaquePointer?) -> String { String(cString: sqlite3_errmsg(db)) }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw ISRCError.cache(Self.message(db)) }
    }

    func get(_ catalogID: String) throws -> Entry? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT isrc, fetched_at, song_json, song_version FROM catalog_isrc WHERE catalog_id = ?", -1, &st, nil) == SQLITE_OK
        else { throw ISRCError.cache(Self.message(db)) }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, catalogID, -1, Self.transient)
        guard sqlite3_step(st) == SQLITE_ROW else { return nil }
        let isrc = sqlite3_column_type(st, 0) == SQLITE_NULL ? nil : String(cString: sqlite3_column_text(st, 0))
        let full = sqlite3_column_type(st, 2) == SQLITE_NULL ? nil
            : try? JSONDecoder().decode(CatalogSong.self, from: Data(String(cString: sqlite3_column_text(st, 2)).utf8))
        return Entry(song: full ?? CatalogSong(isrc: isrc), complete: full != nil && sqlite3_column_int(st, 3) >= Self.songVersion, fetchedAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)))
    }

    func put(_ catalogID: String, song: CatalogSong, at: Date) throws {
        let json = String(decoding: try JSONEncoder().encode(song), as: UTF8.self)
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO catalog_isrc (catalog_id, isrc, fetched_at, song_json, song_version) VALUES (?, ?, ?, ?, ?)", -1, &st, nil) == SQLITE_OK
        else { throw ISRCError.cache(Self.message(db)) }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, catalogID, -1, Self.transient)
        if let isrc = song.isrc { sqlite3_bind_text(st, 2, isrc, -1, Self.transient) } else { sqlite3_bind_null(st, 2) }
        sqlite3_bind_double(st, 3, at.timeIntervalSince1970)
        sqlite3_bind_text(st, 4, json, -1, Self.transient)
        sqlite3_bind_int(st, 5, Self.songVersion)
        guard sqlite3_step(st) == SQLITE_DONE else { throw ISRCError.cache(Self.message(db)) }
    }
}
