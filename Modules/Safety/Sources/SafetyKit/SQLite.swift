import Foundation
import SQLite3

public enum HistoryError: Error, Sendable, Equatable {
    case sqlite(Int32)
    case unsupportedSchema
    case invalidInput
    case detailLimited
    case corruptRow
}

enum Parameter {
    case text(String), number(Int64), real(Double), null
    static func optional(_ value: String?) -> Self { value.map(Self.text) ?? .null }
    static func date(_ date: Date) -> Self { .real(date.timeIntervalSince1970) }
}

struct Row {
    let statement: OpaquePointer
    func number(_ index: Int32) -> Int64 { sqlite3_column_int64(statement, index) }
    func string(_ index: Int32) -> String {
        guard let raw = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: raw)
    }
    func decode<T: Decodable>(_ index: Int32, as type: T.Type) throws -> T {
        guard let value = try? JSONDecoder().decode(T.self, from: Data(string(index).utf8)) else {
            throw HistoryError.corruptRow
        }
        return value
    }
}

/// Access the connection only inside the store's serial queue.
final class SQLite {
    private let handle: OpaquePointer

    init(url: URL) throws {
        var db: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &db,
                                   SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil)
        guard code == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw HistoryError.sqlite(code)
        }
        handle = db
        sqlite3_busy_timeout(db, 250)
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 1 << 20)
    }

    deinit { sqlite3_close_v2(handle) }

    func rows<T>(_ sql: String, _ parameters: [Parameter] = [], read: (Row) throws -> T) throws -> [T] {
        var ptr: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &ptr, nil)
        guard result == SQLITE_OK, let ptr else { throw HistoryError.sqlite(result) }
        defer { sqlite3_finalize(ptr) }
        for (index, parameter) in parameters.enumerated() {
            let i = Int32(index + 1)
            let code: Int32
            switch parameter {
            case let .text(s):
                guard !s.utf8.contains(0) else { throw HistoryError.invalidInput }
                code = sqlite3_bind_text(ptr, i, s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case let .number(n): code = sqlite3_bind_int64(ptr, i, n)
            case let .real(d):
                guard d.isFinite else { throw HistoryError.invalidInput }
                code = sqlite3_bind_double(ptr, i, d)
            case .null: code = sqlite3_bind_null(ptr, i)
            }
            guard code == SQLITE_OK else { throw HistoryError.sqlite(code) }
        }
        var output: [T] = []
        while true {
            switch sqlite3_step(ptr) {
            case SQLITE_DONE: return output
            case SQLITE_ROW: output.append(try read(Row(statement: ptr)))
            default: throw HistoryError.sqlite(sqlite3_errcode(handle))
            }
        }
    }

    func execute(_ sql: String, _ parameters: [Parameter] = []) throws {
        _ = try rows(sql, parameters) { _ in () }
    }

    var changedRows: Int { Int(sqlite3_changes(handle)) }

    func scalar(_ sql: String, _ parameters: [Parameter] = []) throws -> Int64 {
        try rows(sql, parameters) { $0.number(0) }.first ?? 0
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func configure(maxBytes: Int64) throws {
        let version = try scalar("PRAGMA user_version")
        guard (0...2).contains(version) else { throw HistoryError.unsupportedSchema }
        try execute("PRAGMA foreign_keys=ON")
        try execute("PRAGMA secure_delete=ON")
        try execute("PRAGMA temp_store=MEMORY")
        let mode = try rows("PRAGMA journal_mode=WAL") { $0.string(0) }.first
        guard mode == "wal" else { throw HistoryError.sqlite(SQLITE_CANTOPEN) }
        try execute("PRAGMA wal_autocheckpoint=128")
        try execute("PRAGMA journal_size_limit=524288")
        let pageSize = try scalar("PRAGMA page_size")
        try execute("PRAGMA max_page_count=\((maxBytes - min(maxBytes / 4, 4 * mib)) / pageSize)")
        if version == 0 {
            try transaction {
                try execute("""
                    CREATE TABLE metrics (
                        scope TEXT NOT NULL, kind TEXT NOT NULL, resolution INTEGER NOT NULL,
                        start INTEGER NOT NULL, project TEXT, minimum INTEGER NOT NULL,
                        maximum INTEGER NOT NULL, last INTEGER NOT NULL, observed REAL NOT NULL,
                        samples INTEGER NOT NULL, epoch INTEGER NOT NULL, coverage TEXT NOT NULL,
                        PRIMARY KEY(scope, kind, resolution, start))
                    """)
                try execute("CREATE INDEX expiry ON metrics(resolution, start)")
                try execute("CREATE INDEX owner ON metrics(project)")
                try execute("""
                    CREATE TABLE incidents (
                        id TEXT PRIMARY KEY, scope TEXT NOT NULL, project TEXT,
                        seen REAL NOT NULL, open INTEGER NOT NULL, payload TEXT NOT NULL)
                    """)
                try execute("CREATE INDEX recent ON incidents(seen DESC)")
                try execute("CREATE INDEX byProject ON incidents(project)")
                try execute("CREATE INDEX byScope ON incidents(scope)")
                try execute("CREATE TABLE checkpoint (slot INTEGER PRIMARY KEY CHECK(slot=1), at REAL, payload TEXT)")
                try execute("CREATE TABLE flags (name TEXT PRIMARY KEY)")
                try execute("PRAGMA user_version=1")
            }
        }
        if version < 2 {
            try transaction {
                try execute("""
                    CREATE TABLE events (
                        id TEXT PRIMARY KEY, observed REAL NOT NULL, expires REAL NOT NULL,
                        project TEXT, optional INTEGER NOT NULL, payload TEXT NOT NULL)
                    """)
                try execute("CREATE INDEX eventTime ON events(observed DESC, id)")
                try execute("CREATE INDEX eventExpiry ON events(expires)")
                try execute("CREATE INDEX eventProject ON events(project)")
                try execute("PRAGMA user_version=2")
            }
        }
    }
}
