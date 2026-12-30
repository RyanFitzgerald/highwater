import XCTest

@testable import Highwater

final class StorageChangeTests: XCTestCase {
  private let start = Date(timeIntervalSince1970: 1_700_000_000)

  private func change(_ path: String, _ bytes: Int64, after seconds: TimeInterval = 0)
    -> FolderDelta
  {
    FolderDelta(id: path, date: start.addingTimeInterval(seconds), bytes: bytes)
  }

  func testGitMetadataKeepsOriginalPathsAndNetChange() throws {
    let state = ProjectState(
      health: "Live",
      changes: [
        change(".git/objects/ab", 500, after: -1),
        change(".git/objects/ab", 32),
        change(".git/objects/ab", -12, after: 1),
        change(".git/refs/t3/run", -9),
        change(".git", 3),
        change(".github/workflows", 4),
        change("", 2),
        change("dist", 1),
      ])
    let groups = StorageChangeGroup.groups(for: state, since: start)
    XCTAssertEqual(groups.map(\.id), [".git", ".github", "", "dist"])
    let git = try XCTUnwrap(groups.first)
    XCTAssertEqual(git.title, "Git metadata (.git)")
    XCTAssertEqual(git.bytes, 14)
    XCTAssertEqual(git.paths, [".git/objects/ab": 20, ".git/refs/t3/run": -9, ".git": 3])
    XCTAssertEqual(groups.map(\.canExpand), [true, true, false, false])
    XCTAssertEqual(groups.first { $0.id.isEmpty }?.title, "Project root")
  }

  func testNetZeroPathsDropButOffsettingFoldersStayVisible() throws {
    let state = ProjectState(
      health: "Live",
      changes: [
        change("build/out", 42), change("build/out", -42, after: 5),
        change("src/old", -12), change("src/new", 12), change("empty", 0),
      ])
    let groups = StorageChangeGroup.groups(for: state, since: start)
    XCTAssertEqual(groups.map(\.id), ["src"])
    let source = try XCTUnwrap(groups.first)
    XCTAssertEqual(source.bytes, 0)
    XCTAssertEqual(source.visiblePaths.map(\.key), ["src/new", "src/old"])
    XCTAssertTrue(StorageChangeGroup.groups(for: state, since: start.addingTimeInterval(6)).isEmpty)
  }

  func testBoundedPathsIncludeLargestDecreasesAndUseStableTies() throws {
    var state = ProjectState(health: "Live")
    state.changes = (0..<1000).map { change(".git/objects/\($0)", 1) }
    state.changes += [
      change(".git/refs/t3/z", -2000), change("vendor/sub", 1000), change("build", -1000),
    ]
    let groups = StorageChangeGroup.groups(for: state, since: start)
    XCTAssertEqual(groups.map(\.id), [".git", "build", "vendor"])
    let git = try XCTUnwrap(groups.first)
    XCTAssertEqual(git.bytes, -1000)
    XCTAssertEqual(git.paths.count, 1001)
    XCTAssertEqual(git.visiblePaths.count, StorageChangeGroup.pathLimit)
    XCTAssertEqual(git.visiblePaths.first?.key, ".git/refs/t3/z")
    state.changes.reverse()
    let reversed = StorageChangeGroup.groups(for: state, since: start)
    XCTAssertEqual(reversed.map(\.id), groups.map(\.id))
    XCTAssertEqual(reversed.first?.visiblePaths.map(\.key), git.visiblePaths.map(\.key))
  }

  func testProgressAndStaleReadingsNeverShowPreviousFolderChanges() {
    var state = ProjectState()
    state.directories = 17
    state.scannedBytes = 2048
    XCTAssertEqual(state.storageStatus, "Scanning · 17 folders · 2 KiB so far")
    state.total = 8192
    state.changes = [change("dist", 100)]
    for health in ["Stale", "Paused", "Partial", "Unavailable"] {
      state.health = health
      XCTAssertTrue(state.storageStatus?.contains(health) == true)
      XCTAssertTrue(StorageChangeGroup.groups(for: state, since: start).isEmpty)
    }
    state.health = "Live"
    XCTAssertNil(state.storageStatus)
    state.truncated = true
    XCTAssertTrue(state.storageDetailIncomplete)
    XCTAssertNotNil(state.storageStatus)
    XCTAssertEqual(StorageChangeGroup.groups(for: state, since: start).first?.bytes, 100)
  }
}
