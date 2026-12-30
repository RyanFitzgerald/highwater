import XCTest
@testable import DiskKit

final class StorageScanTests: XCTestCase {
    let fm = FileManager.default
    private var base: URL!

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        base = URL(fileURLWithPath: try canonical(base.path))
    }

    override func tearDownWithError() throws { try fm.removeItem(at: base) }

    @discardableResult
    private func file(_ path: String, _ bytes: Int = 4096) throws -> Int64 {
        let url = base.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw DiskError.access }
        return info.st_blocks * 512
    }

    func testSourcesAreExclusiveButTreeIncludesNestedCategories() throws {
        let root = try file("overview")
        let source = try file("workspace/src/test")
        let package = try file("workspace/node_modules/pkg/dist/a", 65536)
        let app = try file("Example.app/Contents/Resources/node_modules/b", 32768)
        let git = try file("workspace/.git/objects/pack/abc")
        let scan = try StorageReport.scan(base)
        XCTAssertEqual(scan.totals.skipped, 0)
        XCTAssertEqual(scan.totals.files, 5)
        XCTAssertEqual(scan.totals.bytes, root + source + package + app + git)
        XCTAssertEqual(scan.totals.categories, [.applications: app, .dependencies: package, .other: root + source, .git: git])
        XCTAssertEqual(scan.sources[.dependencies]?.first?.path, base.path + "/workspace/node_modules")
        XCTAssertEqual(scan.sources.values.flatMap { $0 }.reduce(0) { $0 + $1.bytes }, scan.totals.bytes)
        XCTAssertEqual(scan.children[base.path + "/workspace"]?.bytes, source + package + git)
        XCTAssertEqual(scan.largestFiles.first?.bytes, package)
    }

    func testLinksAndSparseFiles() throws {
        let size = try file("scan/item", 65536)
        try file("outside/hidden", 131072)
        let scope = base.appendingPathComponent("scan")
        try fm.linkItem(at: scope.appendingPathComponent("item"), to: scope.appendingPathComponent("hardlink"))
        try fm.createSymbolicLink(at: scope.appendingPathComponent("loop"), withDestinationURL: base)
        let sparse = scope.appendingPathComponent("image")
        try Data().write(to: sparse)
        let output = try FileHandle(forWritingTo: sparse)
        try output.seek(toOffset: 1 << 30)
        try output.write(contentsOf: Data([1]))
        try output.close()
        var info = stat()
        XCTAssertEqual(lstat(sparse.path, &info), 0)
        let scan = try StorageReport.scan(scope)
        XCTAssertEqual(scan.totals.files, 2)
        XCTAssertEqual(scan.totals.bytes, size + info.st_blocks * 512)
        XCTAssertEqual(scan.largestFiles.count, 2)
    }

    func testLargeListsRetainOnlyTopEntriesAndKeepTotal() throws {
        var sum: Int64 = 0
        for i in 0..<121 { sum += try file("folder-\(i)/file") }
        let largest = try file("last/file", 512 * 1024)
        let scan = try StorageReport.scan(base)
        XCTAssertEqual(scan.totals.bytes, sum + largest)
        XCTAssertEqual(scan.largestFiles.count, 100)
        XCTAssertEqual(scan.largestFiles.first?.bytes, largest)
        XCTAssertEqual(scan.children[base.path]?.items.count, 30)
        XCTAssertEqual(scan.sources[.other]?.count, 50)
        XCTAssertEqual(scan.sources[.other]?.first?.bytes, largest)
    }

    func testNoFilesAndMissingRoot() throws {
        let scan = try StorageReport.scan(base)
        XCTAssertEqual(scan.totals.bytes, 0)
        XCTAssertTrue(scan.largestFiles.isEmpty)
        XCTAssertThrowsError(try StorageReport.scan(base.appendingPathComponent("missing")))
    }

    @MainActor func testCancellationDoesNotReturnAPartialReport() async throws {
        try file("one")
        let root = try XCTUnwrap(base)
        let job = Task.detached {
            try StorageReport.scan(root) { _ in
                withUnsafeCurrentTask { task in task?.cancel() }
            }
        }
        do {
            _ = try await job.value
            XCTFail("The scan should stop")
        } catch is CancellationError {}
    }
}
