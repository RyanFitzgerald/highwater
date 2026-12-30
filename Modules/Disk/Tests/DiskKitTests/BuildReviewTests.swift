import XCTest
@testable import DiskKit

final class BuildReviewTests: XCTestCase, @unchecked Sendable {
    private let fm = FileManager.default
    private var project: URL!
    private var folder: URL!
    private var file: URL!
    private var root: DiskRoot { DiskRoot(id: "demo", path: project.path) }

    override func setUpWithError() throws {
        project = URL(fileURLWithPath: try canonical(fm.temporaryDirectory.path)).appendingPathComponent(UUID().uuidString)
        folder = project.appendingPathComponent(".build/arm64-apple-macosx/debug/Modules")
        file = folder.appendingPathComponent("Example.swiftmodule")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for marker in ["Package.swift", ".build/build.db", ".build/workspace-state.json"] {
            try Data([0]).write(to: project.appendingPathComponent(marker))
        }
        try Data([42]).write(to: file)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: project) }

    private func assertRefused(_ review: BuildReview, active: Bool = false) async {
        do {
            _ = try await review.move(validate: { !active }) { _ in XCTFail("Unsafe move") }
            XCTFail("Expected refusal")
        } catch {}
    }

    func testExplicitMoveTouchesOnlyConfirmedFolder() async throws {
        let review = try XCTUnwrap(BuildReview.inspect(root).first)
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        let destination = project.appendingPathComponent("fake-trash")
        let result = try await review.move(validate: { true }) { source in
            XCTAssertEqual(source.path, self.folder.path)
            try self.fm.moveItem(at: source, to: destination)
        }
        XCTAssertNotNil(result.before)
        XCTAssertNotNil(result.after)
        XCTAssertTrue(fm.fileExists(atPath: destination.appendingPathComponent(file.lastPathComponent).path))
        XCTAssertTrue(fm.fileExists(atPath: project.appendingPathComponent("Package.swift").path))
        await assertRefused(review)
    }

    func testScopeActivityAndReopenedFile() async throws {
        let review = try XCTUnwrap(BuildReview.inspect(root).first)
        await assertRefused(review, active: true)
        let excluded = DiskRoot(id: root.id, path: root.path, exclusions: [".build"])
        XCTAssertTrue(BuildReview.inspect(excluded).isEmpty)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        await assertRefused(review)
        XCTAssertTrue(fm.fileExists(atPath: file.path))
    }

    func testChangedReplacedAndMovedFolders() async throws {
        let original = try XCTUnwrap(BuildReview.inspect(root).first)
        try Data([1, 2]).write(to: file)
        await assertRefused(original)
        let replacement = try XCTUnwrap(BuildReview.inspect(root).first)
        let other = folder.deletingLastPathComponent().appendingPathComponent("saved")
        try fm.moveItem(at: folder, to: other)
        await assertRefused(replacement)
        try fm.copyItem(at: other, to: folder)
        await assertRefused(replacement)
        try fm.removeItem(at: folder)
        try fm.createSymbolicLink(at: folder, withDestinationURL: other)
        XCTAssertTrue(BuildReview.inspect(root).isEmpty)
        await assertRefused(replacement)
    }

    func testRejectsUnrelatedFilesRepositoriesAndLinks() throws {
        for name in ["notes", ".git", "other.swiftdoc"] {
            let url = folder.appendingPathComponent(name)
            try Data([1]).write(to: url)
            XCTAssertTrue(BuildReview.inspect(root).isEmpty)
            try fm.removeItem(at: url)
        }
        let link = folder.appendingPathComponent("Example.swiftdoc")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertTrue(BuildReview.inspect(root).isEmpty)
        try fm.removeItem(at: link)
        try fm.linkItem(at: file, to: link)
        XCTAssertTrue(BuildReview.inspect(root).isEmpty)
    }
}
