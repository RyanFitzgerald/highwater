import Foundation
import SQLite3

final class Directory {
    let inode: ino_t
    var direct: Int64
    // Nil until this directory has a complete live baseline.
    var directFiles: Int?
    var total: Int64
    var children = Set<String>()
    var scanned: Double

    init(_ inode: ino_t, direct: Int64 = 0, total: Int64 = 0, scanned: Double = 0) {
        self.inode = inode
        self.direct = direct
        self.total = total
        self.scanned = scanned
    }
}

private final class Statement {
    let handle: OpaquePointer
    init(_ database: OpaquePointer, _ sql: String) throws {
        var value: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &value, nil) == SQLITE_OK, let value else {
            throw DiskError.storage
        }
        handle = value
    }

    deinit { sqlite3_finalize(handle) }

    func bind(_ index: Int32, _ value: String) throws {
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(handle, index, value, -1, copy) == SQLITE_OK else { throw DiskError.storage }
    }

    func bind(_ index: Int32, _ value: Int64) throws {
        guard sqlite3_bind_int64(handle, index, value) == SQLITE_OK else { throw DiskError.storage }
    }

    func next() throws -> Bool {
        switch sqlite3_step(handle) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw DiskError.storage
        }
    }

    func run() throws {
        guard try !next(), sqlite3_reset(handle) == SQLITE_OK else { throw DiskError.storage }
    }

    func text(_ index: Int32) -> String { String(cString: sqlite3_column_text(handle, index)) }
    func number(_ index: Int32) -> Int64 { sqlite3_column_int64(handle, index) }
}

struct Checkpoint {
    let identity: String
    let scope: String
    let stream: String
    let cursor: UInt64
    let complete: Bool
}

// Only the monitor queue owns this connection. A partial generation is never a replay source.
final class Index {
    let url: URL
    private let db: OpaquePointer
    init(_ url: URL, pageLimit: Int = 12_288) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var connection: OpaquePointer?
        let filename = joined(try canonical(url.deletingLastPathComponent().path), url.lastPathComponent)
        let result = sqlite3_open_v2(filename, &connection,
                                     SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        guard result == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw DiskError.storage
        }
        db = connection
        chmod(filename, 0o600)
        try execute("""
            PRAGMA foreign_keys=ON;
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=256;
            PRAGMA journal_size_limit=2097152;
            PRAGMA max_page_count=\(pageLimit);
            CREATE TABLE IF NOT EXISTS diskRoots(
                id TEXT PRIMARY KEY, identity TEXT NOT NULL, scope TEXT NOT NULL,
                stream TEXT NOT NULL, cursor INTEGER NOT NULL, complete INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS diskDirectories(
                root TEXT NOT NULL REFERENCES diskRoots(id) ON DELETE CASCADE,
                path TEXT NOT NULL, parent TEXT NOT NULL, inode INTEGER NOT NULL,
                direct INTEGER NOT NULL, total INTEGER NOT NULL, scanned INTEGER NOT NULL,
                PRIMARY KEY(root,path)) WITHOUT ROWID;
            DROP INDEX IF EXISTS diskParent;
            DROP INDEX IF EXISTS diskIdentity;
            PRAGMA user_version=2;
            """)
        // Keep v1 checkpoints readable. Old rows have unknown direct file counts.
        let columns = try Statement(db, "SELECT 1 FROM pragma_table_info('diskDirectories') WHERE name='files'")
        if try !columns.next() {
            try execute("ALTER TABLE diskDirectories ADD COLUMN files INTEGER NOT NULL DEFAULT -1")
        }
    }

    deinit { sqlite3_close(db) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw DiskError.storage }
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func purge(except ids: Set<String>) throws {
        let roots = try Statement(db, "SELECT id FROM diskRoots")
        var obsolete = [String]()
        while try roots.next() {
            let id = roots.text(0)
            if !ids.contains(id) { obsolete.append(id) }
        }
        for id in obsolete {
            let delete = try Statement(db, "DELETE FROM diskRoots WHERE id=?")
            try delete.bind(1, id)
            try delete.run()
        }
    }

    func checkpoint(_ id: String) throws -> Checkpoint? {
        let row = try Statement(db, "SELECT identity,scope,stream,cursor,complete FROM diskRoots WHERE id=?")
        try row.bind(1, id)
        guard try row.next() else { return nil }
        return Checkpoint(identity: row.text(0), scope: row.text(1), stream: row.text(2),
                          cursor: UInt64(bitPattern: row.number(3)), complete: row.number(4) != 0)
    }

    func invalidate(_ id: String, location: Location, scope: String) throws {
        try transaction {
            let row = try Statement(db, """
                INSERT INTO diskRoots VALUES(?,?,?,?,0,0)
                ON CONFLICT(id) DO UPDATE SET scope=excluded.scope,stream=excluded.stream,cursor=0,complete=0
                """)
            try row.bind(1, id)
            try row.bind(2, location.identity)
            try row.bind(3, scope)
            try row.bind(4, location.uuid)
            try row.run()
        }
    }

    func clearPage(_ id: String) throws -> Bool {
        let row = try Statement(db, """
            DELETE FROM diskDirectories WHERE root=?1 AND path IN
            (SELECT path FROM diskDirectories WHERE root=?1 LIMIT 512)
            """)
        try row.bind(1, id)
        try row.run()
        return sqlite3_changes(db) == 512
    }

    func loadPage(_ id: String, after: String?, consume: (String, Directory) throws -> Void) throws -> String? {
        let query = after == nil ? "" : " AND path>?"
        let row = try Statement(db, """
            SELECT path,inode,direct,total,scanned,files FROM diskDirectories
            WHERE root=?\(query) ORDER BY path LIMIT 512
            """)
        try row.bind(1, id)
        if let after { try row.bind(2, after) }
        var count = 0
        var last: String?
        while try row.next() {
            let path = row.text(0)
            let node = Directory(UInt64(bitPattern: row.number(1)), direct: row.number(2),
                                 total: row.number(3), scanned: Double(row.number(4)))
            guard node.direct >= 0, node.total >= node.direct else { throw DiskError.storage }
            if row.number(5) >= 0 { node.directFiles = Int(row.number(5)) }
            try consume(path, node)
            last = path
            count += 1
        }
        return count == 512 ? last : nil
    }

    // A nil cursor means more chunks follow. If interrupted, replay is disabled until a full scan.
    func save(_ id: String, dirty: Set<String>, rows: [String: Directory], cursor: UInt64?) throws {
        try transaction {
            let put = try Statement(db, "INSERT OR REPLACE INTO diskDirectories VALUES(?,?,?,?,?,?,?,?)")
            let delete = try Statement(db, "DELETE FROM diskDirectories WHERE root=? AND path=?")
            for path in dirty {
                guard let node = rows[path] else {
                    try delete.bind(1, id)
                    try delete.bind(2, path)
                    try delete.run()
                    continue
                }
                try put.bind(1, id)
                try put.bind(2, path)
                try put.bind(3, parentPath(path))
                try put.bind(4, Int64(bitPattern: node.inode))
                try put.bind(5, node.direct)
                try put.bind(6, node.total)
                try put.bind(7, Int64(node.scanned))
                try put.bind(8, Int64(node.directFiles ?? -1))
                try put.run()
            }
            let update = try Statement(db, "UPDATE diskRoots SET cursor=?,complete=? WHERE id=?")
            try update.bind(1, Int64(bitPattern: cursor ?? 0))
            try update.bind(2, cursor == nil ? 0 : 1)
            try update.bind(3, id)
            try update.run()
        }
    }
}
