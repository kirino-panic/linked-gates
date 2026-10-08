import Foundation
import SQLite3

/// SQLite cache: `catalog_id → isrc, fetched_at`. `isrc` is NULL for a cached "no ISRC / not found".
/// Not thread-safe by itself; `ISRCResolver` (an actor) owns it.
final class ISRCCache {
    struct Entry { var isrc: String?; var fetchedAt: Date }

    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// `path` may be ":memory:". Parent directories are created.
    init(path: String) throws {
        if path != ":memory:" {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
        }
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw ISRCError.cache(Self.message(db)) }
        try exec("CREATE TABLE IF NOT EXISTS catalog_isrc (catalog_id TEXT PRIMARY KEY, isrc TEXT, fetched_at REAL NOT NULL)")
    }

    deinit { sqlite3_close(db) }

    private static func message(_ db: OpaquePointer?) -> String { String(cString: sqlite3_errmsg(db)) }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw ISRCError.cache(Self.message(db)) }
    }

    func get(_ catalogID: String) throws -> Entry? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT isrc, fetched_at FROM catalog_isrc WHERE catalog_id = ?", -1, &st, nil) == SQLITE_OK
        else { throw ISRCError.cache(Self.message(db)) }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, catalogID, -1, Self.transient)
        guard sqlite3_step(st) == SQLITE_ROW else { return nil }
        let isrc = sqlite3_column_type(st, 0) == SQLITE_NULL ? nil : String(cString: sqlite3_column_text(st, 0))
        return Entry(isrc: isrc, fetchedAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 1)))
    }

    func put(_ catalogID: String, isrc: String?, at: Date) throws {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO catalog_isrc (catalog_id, isrc, fetched_at) VALUES (?, ?, ?)", -1, &st, nil) == SQLITE_OK
        else { throw ISRCError.cache(Self.message(db)) }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, catalogID, -1, Self.transient)
        if let isrc { sqlite3_bind_text(st, 2, isrc, -1, Self.transient) } else { sqlite3_bind_null(st, 2) }
        sqlite3_bind_double(st, 3, at.timeIntervalSince1970)
        guard sqlite3_step(st) == SQLITE_DONE else { throw ISRCError.cache(Self.message(db)) }
    }
}
