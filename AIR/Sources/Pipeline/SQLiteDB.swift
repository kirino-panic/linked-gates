import Foundation
import SQLite3

enum SQLValue: Equatable {
    case int(Int64), double(Double), text(String), null
    var string: String? { if case let .text(s) = self { return s } else { return nil } }
    var int64: Int64? { if case let .int(i) = self { return i } else { return nil } }
    var dbl: Double? { switch self { case let .double(d): return d; case let .int(i): return Double(i); default: return nil } }
}

public enum PipelineError: Error, Equatable { case sqlite(String) }

/// Tiny serialized SQLite wrapper (the pipeline owns one database file for queue + match cache).
final class SQLiteDB: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String) throws {
        if path != ":memory:" {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        }
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw PipelineError.sqlite(String(cString: sqlite3_errmsg(db))) }
        sqlite3_busy_timeout(db, 3000)
    }
    deinit { sqlite3_close(db) }

    private func err() -> PipelineError { .sqlite(String(cString: sqlite3_errmsg(db))) }

    @discardableResult
    func run(_ sql: String, _ binds: [SQLValue] = []) throws -> Int64 {
        lock.lock(); defer { lock.unlock() }
        _ = try rowsLocked(sql, binds)
        return sqlite3_last_insert_rowid(db)
    }

    /// Runs a write and returns how many rows it changed (used for atomic claims).
    func changes(_ sql: String, _ binds: [SQLValue] = []) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        _ = try rowsLocked(sql, binds)
        return Int(sqlite3_changes(db))
    }

    func rows(_ sql: String, _ binds: [SQLValue] = []) throws -> [[SQLValue]] {
        lock.lock(); defer { lock.unlock() }
        return try rowsLocked(sql, binds)
    }

    private func rowsLocked(_ sql: String, _ binds: [SQLValue]) throws -> [[SQLValue]] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw err() }
        defer { sqlite3_finalize(st) }
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case let .int(v): sqlite3_bind_int64(st, idx, v)
            case let .double(v): sqlite3_bind_double(st, idx, v)
            case let .text(v): sqlite3_bind_text(st, idx, v, -1, Self.transient)
            case .null: sqlite3_bind_null(st, idx)
            }
        }
        var out: [[SQLValue]] = []
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw err() }
            out.append((0..<sqlite3_column_count(st)).map { c in
                switch sqlite3_column_type(st, c) {
                case SQLITE_INTEGER: return .int(sqlite3_column_int64(st, c))
                case SQLITE_FLOAT: return .double(sqlite3_column_double(st, c))
                case SQLITE_TEXT: return .text(String(cString: sqlite3_column_text(st, c)))
                default: return .null
                }
            })
        }
        return out
    }
}
