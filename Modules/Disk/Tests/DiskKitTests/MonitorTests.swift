import XCTest
import SQLite3
import CoreServices
@testable import DiskKit

private final class Results: @unchecked Sendable {
    private let lock = NSCondition()
    private var items = [DiskSnapshot]()

    func record(_ snapshot: DiskSnapshot) {
        lock.lock()
        items.append(snapshot)
        lock.broadcast()
        lock.unlock()
    }

    var all: [DiskSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func wait(_ id: String = "a", timeout: Double = 8, after: Int = 0,
              until: (DiskSnapshot) -> Bool = { $0.health == .live }) throws -> DiskSnapshot {
        let deadline = Date().addingTimeInterval(timeout)
        lock.lock()
        defer { lock.unlock() }
        while true {
            if let result = items.dropFirst(after).first(where: { $0.id == id && until($0) }) { return result }
            if !lock.wait(until: deadline) {
                let detail = items.suffix(6).map { "\($0.id) \($0.health) \($0.totalBytes) \($0.reason ?? "")" }
                XCTFail("No matching snapshot: \(detail)")
                throw DiskError.transient
            }
        }
    }
}

final class MonitorTests: XCTestCase {
    private let fm = FileManager.default
    private var base: URL!
    private var project: URL!
    private var monitor: DiskMonitor!
    private let data = Data(repeating: 43, count: 64 * 1024)
    private var database: URL { base.appendingPathComponent("state/disk.sqlite") }
    private var root: DiskRoot { DiskRoot(id: "a", path: project.path) }

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        project = base.appendingPathComponent("project")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
    }

    private func stop() {
        let closed = expectation(description: "closed")
        monitor.stop { closed.fulfill() }
        wait(for: [closed], timeout: 5)
        monitor = nil
    }

    override func tearDownWithError() throws {
        if monitor != nil { stop() }
        try fm.removeItem(at: base)
    }

    private func start(_ roots: [DiskRoot]? = nil, store: URL? = nil) -> Results {
        let results = Results()
        monitor = DiskMonitor(databaseURL: store ?? database) { results.record($0) }
        monitor.setRoots(roots ?? [root])
        return results
    }

    private func count(_ url: URL) throws -> Int64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw DiskError.access }
        if info.st_mode & S_IFMT == S_IFREG { return info.st_blocks * 512 }
        if info.st_mode & S_IFMT != S_IFDIR { return 0 }
        return try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).reduce(0) {
            try $0 + count($1)
        }
    }

    func testEmptyFileBurstIsVisibleWithoutAllocationGrowth() throws {
        let feed = start()
        _ = try feed.wait()
        for index in 0..<50 {
            try Data().write(to: project.appendingPathComponent("burst-\(index)"))
        }
        _ = try feed.wait { $0.changes.contains { $0.fileCountDelta > 0 } }
        XCTAssertEqual(feed.all.flatMap(\.changes).map(\.fileCountDelta).reduce(0,+), 50)
    }

    func testAlreadyOpenAppendTruncateAndMove() throws {
        let logs = project.appendingPathComponent(".next/📦 logs")
        let sibling = project.appendingPathComponent("clean")
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
        let log = logs.appendingPathComponent("open")
        try data.write(to: log)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let feed = start()
        let initial = try feed.wait()
        XCTAssertEqual(initial.totalBytes, try count(project))
        XCTAssertEqual(initial.deltaBytes, 0)
        XCTAssertEqual(initial.directoriesVisited, 4)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        let grown = try count(project)
        let second = try feed.wait(timeout: 7) { $0.totalBytes == grown && $0.deltaBytes > 0 }
        XCTAssertEqual(second.deltaBytes, grown - initial.totalBytes)
        XCTAssertEqual(second.changes.first?.relativePath, ".next/📦 logs")
        XCTAssertEqual(second.directoriesVisited, 5)
        try handle.truncate(atOffset: 0)
        let small = try feed.wait { $0.deltaBytes < 0 }
        XCTAssertEqual(small.totalBytes, try count(project))
        try handle.write(contentsOf: data)
        try handle.close()
        let bytes = try count(project)
        let new = try feed.wait(after: feed.all.firstIndex { $0.deltaBytes < 0 }!) { $0.deltaBytes > 0 }
        XCTAssertEqual(new.totalBytes, bytes)
        let marker = feed.all.count
        let other = sibling.appendingPathComponent("moved")
        try fm.moveItem(at: log, to: other)
        let moved = try feed.wait(after: marker) { !$0.changes.isEmpty }
        XCTAssertEqual(moved.totalBytes, try count(project))
        XCTAssertEqual(moved.deltaBytes, 0)
        XCTAssertEqual(Set(moved.changes.map(\.relativePath)), [".next/📦 logs", "clean"])
        try fm.removeItem(at: other)
        _ = try feed.wait(after: marker) { $0.totalBytes == 0 && $0.deltaBytes < 0 }
    }

    func testClosedFileAndAtomicReplace() throws {
        let log = project.appendingPathComponent("new")
        let feed = start()
        _ = try feed.wait()
        try data.write(to: log)
        let first = try feed.wait { $0.totalBytes > 0 }
        XCTAssertEqual(first.deltaBytes, try count(project))
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.close()
        let second = try feed.wait { $0.totalBytes > first.totalBytes }
        XCTAssertEqual(second.totalBytes, try count(project))
        try data.write(to: log, options: .atomic)
        let last = try feed.wait { $0.deltaBytes < 0 }
        XCTAssertEqual(last.totalBytes, try count(project))
    }

    func testIndexedTotalsAndLargestFoldersSurviveRestart() throws {
        let folder = project.appendingPathComponent("node_modules/pkg")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent("one"))
        try data.write(to: folder.appendingPathComponent("two"))
        try data.write(to: project.appendingPathComponent("root-file"))
        for _ in 0..<2 {
            let result = try start().wait()
            let details = result.diagnostics
            XCTAssertEqual(details.indexedFiles, 3)
            XCTAssertEqual(details.indexedDirectories, 3)
            XCTAssertNil(details.scannedBytes)
            XCTAssertEqual(details.largestFolders.map(\.path), ["node_modules", ""])
            XCTAssertEqual(details.largestFolders.first?.bytes, try count(folder))
            XCTAssertEqual(details.largestFolders.reduce(0) { $0 + $1.bytes }, try count(project))
            stop()
        }
    }

    func testUpgradeKeepsAllocationWithoutInventingFileCounts() throws {
        let file = project.appendingPathComponent("existing")
        try data.write(to: file)
        let baseline = try start().wait()
        stop()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        let downgrade = """
            ALTER TABLE diskDirectories DROP COLUMN files;
            CREATE INDEX diskParent ON diskDirectories(root,parent);
            CREATE INDEX diskIdentity ON diskDirectories(root,inode);
            PRAGMA user_version=1;
            """
        XCTAssertEqual(sqlite3_exec(db, downgrade, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        let result = try start().wait()
        XCTAssertFalse(result.diagnostics.memoryOnly)
        XCTAssertEqual(result.totalBytes, baseline.totalBytes)
        XCTAssertEqual(result.deltaBytes, 0)
        XCTAssertNotEqual(result.diagnostics.indexedFiles, 0)
    }

    func testCursorRestartAndLoss() throws {
        let feed = start()
        _ = try feed.wait()
        stop()
        try data.write(to: project.appendingPathComponent("during-gap"))
        let second = start()
        let baseline = try second.wait()
        XCTAssertEqual(baseline.totalBytes, try count(project))
        XCTAssertEqual(baseline.deltaBytes, 0)
        XCTAssertTrue(baseline.diagnostics.resumedFromCursor, "\(baseline.diagnostics) \(second.all.map { $0.reason ?? "-" })")
        monitor.inject(id: "a", event: Event(path: "", flags: UInt32(kFSEventStreamEventFlagKernelDropped), cursor: 0))
        let repaired = try second.wait { $0.health == .live && $0.epoch != baseline.epoch }
        XCTAssertEqual(repaired.deltaBytes, 0)
        XCTAssertEqual(repaired.diagnostics.reconciliations, 1)
        XCTAssertEqual(repaired.totalBytes, try count(project))
    }

    func testOverlapAndNoFollow() throws {
        let nested = project.appendingPathComponent("app")
        let sibling = project.appendingPathComponent("app-old")
        let ignored = project.appendingPathComponent("ignored")
        for path in [nested, sibling, ignored] {
            try fm.createDirectory(at: path, withIntermediateDirectories: true)
            try data.write(to: path.appendingPathComponent(".git"))
        }
        try fm.createSymbolicLink(at: sibling.appendingPathComponent("loop"), withDestinationURL: project)
        try fm.linkItem(at: sibling.appendingPathComponent(".git"), to: sibling.appendingPathComponent("link"))
        let clone = sibling.appendingPathComponent("clone")
        let source = sibling.appendingPathComponent(".git")
        if clonefile(source.path, clone.path, 0) != 0 {
            XCTAssertTrue(errno == ENOTSUP || errno == EXDEV)
        }
        let sparse = sibling.appendingPathComponent("sparse")
        try Data().write(to: sparse)
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: 1024 * 1024 * 128)
        try handle.close()
        let feed = start([DiskRoot(id: "a", path: project.path, exclusions: ["ignored"]),
                          DiskRoot(id: "b", path: nested.path)])
        let total = try count(sibling) + count(nested)
        XCTAssertEqual(try feed.wait("b").totalBytes, try count(nested))
        let parent = try feed.wait { $0.health == .live && $0.inclusiveBytes == total }
        XCTAssertEqual(parent.totalBytes, try count(sibling))
        let marker = feed.all.count
        try fm.moveItem(at: nested.appendingPathComponent(".git"), to: sibling.appendingPathComponent("transfer"))
        let now = try count(sibling)
        _ = try feed.wait(after: marker) { $0.totalBytes == now }
        _ = try feed.wait("b", after: marker) { $0.totalBytes == 0 }
    }

    func testRootReplacementAndStorageFallback() throws {
        let bad = base.appendingPathComponent("bad")
        try data.write(to: bad)
        let feed = start(store: bad.appendingPathComponent("disk.sqlite"))
        let initial = try feed.wait()
        XCTAssertTrue(initial.diagnostics.memoryOnly)
        XCTAssertNotNil(initial.reason)
        try data.write(to: project.appendingPathComponent("test"))
        _ = try feed.wait { $0.deltaBytes > 0 }
        try fm.moveItem(at: project, to: base.appendingPathComponent("old"))
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        _ = try feed.wait { $0.health == .unavailable }
        let marker = feed.all.count
        monitor.resume()
        _ = try feed.wait(after: marker) { $0.health == .unavailable }
    }

    func testSubtreeRenameAndRemoval() throws {
        let before = project.appendingPathComponent("before")
        let after = project.appendingPathComponent("after")
        let deep = before.appendingPathComponent("tree/.build")
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        try data.write(to: deep.appendingPathComponent("bytes"))
        let feed = start()
        let first = try feed.wait()
        let marker = feed.all.count
        try fm.moveItem(at: before, to: after)
        let moved = try feed.wait(after: marker) { $0.health == .live }
        XCTAssertEqual(moved.totalBytes, first.totalBytes)
        XCTAssertEqual(moved.deltaBytes, 0)
        XCTAssertTrue(moved.changes.isEmpty)
        XCTAssertTrue(moved.relocations.contains { $0.from == "before" && $0.to == "after" })
        let mark = feed.all.count
        try fm.removeItem(at: after)
        let gone = try feed.wait(after: mark) { $0.health == .live && $0.totalBytes == 0 }
        XCTAssertEqual(gone.deltaBytes, -first.totalBytes)
        XCTAssertEqual(moved.diagnostics.indexedFiles, 1)
        XCTAssertEqual(moved.diagnostics.largestFolders.first?.path, "after")
        XCTAssertEqual(gone.diagnostics.indexedFiles, 0)
        XCTAssertTrue(gone.diagnostics.largestFolders.isEmpty)
    }

    func testStreamingAndFairnessDuringWarmup() throws {
        let second = base.appendingPathComponent("second")
        try fm.createDirectory(at: second, withIntermediateDirectories: true)
        for i in 0..<1200 {
            try fm.createDirectory(at: project.appendingPathComponent("child-\(i)"), withIntermediateDirectories: false)
        }
        let feed = start([root, DiskRoot(id: "b", path: second.path)])
        _ = try feed.wait { $0.health == .warming }
        try data.write(to: project.appendingPathComponent("during"))
        try data.write(to: second.appendingPathComponent("in-other-root"))
        let other = try feed.wait("b")
        XCTAssertEqual(other.totalBytes, try count(second))
        let first = try feed.wait()
        XCTAssertEqual(first.deltaBytes, 0)
        XCTAssertEqual(first.totalBytes, try count(project))
        XCTAssertGreaterThanOrEqual(first.directoriesVisited, 1201)
        XCTAssertTrue(first.changes.isEmpty)
        XCTAssertLessThanOrEqual(first.diagnostics.queueDepth, 4096)
    }

    func testPauseResumeAndReplacedRootAcrossRestart() throws {
        let feed = start()
        let baseline = try feed.wait()
        monitor.pause()
        _ = try feed.wait { $0.health == .paused }
        try data.write(to: project.appendingPathComponent("asleep"))
        monitor.resume()
        let resumed = try feed.wait { $0.health == .live && $0.epoch != baseline.epoch }
        XCTAssertEqual(resumed.deltaBytes, 0)
        XCTAssertEqual(resumed.totalBytes, try count(project))
        stop()
        try fm.moveItem(at: project, to: base.appendingPathComponent("renamed"))
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        let next = start()
        _ = try next.wait { $0.health == .unavailable }
        monitor.setRoots([DiskRoot(id: "relinked", path: project.path)])
        XCTAssertEqual(try next.wait("relinked").totalBytes, 0)
    }

    func testMustScanIsScopedAndStaleCursorRequiresBaseline() throws {
        let sub = project.appendingPathComponent("sub")
        try fm.createDirectory(at: sub.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try fm.createDirectory(at: project.appendingPathComponent("clean"), withIntermediateDirectories: true)
        let feed = start()
        let first = try feed.wait()
        let location = try Location(path: project.path)
        let event = Event(path: location.relative + "/sub", flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs),
                          cursor: FSEventsGetCurrentEventId())
        monitor.inject(id: "a", event: event)
        let second = try feed.wait { $0.health == .live && $0.epoch != first.epoch }
        XCTAssertEqual(second.directoriesVisited - first.directoriesVisited, 2)
        XCTAssertEqual(second.deltaBytes, 0)
        stop()
        do {
            let db = try Index(database)
            try db.save("a", dirty: [], rows: [:], cursor: UInt64.max)
        }
        let resumed = try start().wait()
        XCTAssertFalse(resumed.diagnostics.resumedFromCursor)
        XCTAssertEqual(resumed.deltaBytes, 0)
    }

    func testOverflowRebuildsWithoutAlertableGrowth() throws {
        let feed = start()
        let first = try feed.wait()
        let path = try Location(path: project.path).relative
        for i in 0..<4100 {
            monitor.inject(id: "a", event: Event(path: path + "/folder-\(i)", flags: 0, cursor: 0))
        }
        let repaired = try feed.wait { $0.health == .live && $0.epoch != first.epoch }
        XCTAssertEqual(repaired.deltaBytes, 0)
        XCTAssertEqual(repaired.diagnostics.reconciliations, 1)
        XCTAssertEqual(repaired.diagnostics.peakQueueDepth, 4096)
        XCTAssertTrue(feed.all.allSatisfy { $0.diagnostics.queueDepth <= 4096 })
    }

    func testPermissionLossKeepsLastPublishedValue() throws {
        let folder = project.appendingPathComponent("restricted")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try data.write(to: folder.appendingPathComponent("log"))
        let feed = start()
        let first = try feed.wait()
        defer { chmod(folder.path, 0o700) }
        XCTAssertEqual(chmod(folder.path, 0), 0)
        if access(folder.path, R_OK) == 0 { throw XCTSkip("This account can read the restricted fixture.") }
        let path = try Location(path: project.path).relative + "/restricted"
        monitor.inject(id: "a", event: Event(path: path, flags: 0, cursor: 0))
        let lost = try feed.wait { $0.health == .partial }
        XCTAssertEqual(lost.totalBytes, first.totalBytes)
        XCTAssertEqual(lost.deltaBytes, 0)
        XCTAssertNotNil(lost.reason)
    }

    func testWatchSelectionSymlinkAndLocalDatabaseExclusion() throws {
        let alias = base.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: project)
        let file = project.appendingPathComponent("only-data")
        try data.write(to: file)
        let feed = start([DiskRoot(id: "a", path: alias.path)],
                         store: project.appendingPathComponent("support/disk.sqlite"))
        let result = try feed.wait()
        XCTAssertEqual(result.totalBytes, try count(file))
        XCTAssertFalse(result.diagnostics.memoryOnly)
        // FSEvents may ask for another visit to the root while SQLite creates its journal.
        XCTAssertEqual(result.diagnostics.indexedDirectories, 1)
        XCTAssertEqual(result.diagnostics.indexedFiles, 1)
        XCTAssertEqual(result.diagnostics.largestFolders.map(\.path), [""])
    }
}
