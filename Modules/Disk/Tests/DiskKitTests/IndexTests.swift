import XCTest
@testable import DiskKit

final class IndexTests: XCTestCase {
    func testInterruptedCheckpointAndPurge() throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: fixture) }
        let url = fixture.appendingPathComponent("index.sqlite")
        let root = try Location(path: fixture.path)
        let directory = Directory(root.inode, direct: 4096, total: 4096)
        do {
            let db = try Index(url)
            try db.invalidate("a", location: root, scope: "test")
            try db.save("a", dirty: [""], rows: ["": directory], cursor: 21)
        }
        do {
            let db = try Index(url)
            let first = try XCTUnwrap(db.checkpoint("a"))
            XCTAssertTrue(first.complete)
            XCTAssertEqual(first.cursor, 21)
            directory.total = 8192
            directory.direct = 8192
            try db.save("a", dirty: [""], rows: ["": directory], cursor: nil)
        }
        do {
            let db = try Index(url)
            XCTAssertFalse(try XCTUnwrap(db.checkpoint("a")).complete)
            try db.save("a", dirty: [], rows: ["": directory], cursor: 42)
        }
        let db = try Index(url)
        XCTAssertEqual(try XCTUnwrap(db.checkpoint("a")).cursor, 42)
        var total: Int64?
        _ = try db.loadPage("a", after: nil) { _, node in total = node.total }
        XCTAssertEqual(total, 8192)
        try db.purge(except: [])
        XCTAssertNil(try db.checkpoint("a"))
        _ = try db.loadPage("a", after: nil) { _, _ in XCTFail("Orphaned index row") }
    }

    func testCheckedArithmetic() throws {
        XCTAssertThrowsError(try adding(.max, 1))
        var info = stat()
        info.st_blocks = .max
        XCTAssertThrowsError(try allocated(info))
    }

    func testSQLiteFullRollsBackRowsAndCursor() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let db = try Index(root.appendingPathComponent("index.sqlite"), pageLimit: 12)
        let location = try Location(path: root.path)
        try db.invalidate("a", location: location, scope: "test")
        try db.save("a", dirty: [""], rows: ["": Directory(location.inode)], cursor: 31)
        var rows = [String: Directory]()
        for i in 0..<512 { rows["folder-\(i)" + String(repeating: "x", count: 100)] = Directory(ino_t(i)) }
        XCTAssertThrowsError(try db.save("a", dirty: Set(rows.keys), rows: rows, cursor: 32))
        XCTAssertEqual(try db.checkpoint("a")?.cursor, 31)
        _ = try db.loadPage("a", after: nil) { path, _ in XCTAssertEqual(path, "") }
    }
}
