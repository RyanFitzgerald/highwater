import Foundation
import XCTest

@testable import Highwater

final class ReclaimTests: XCTestCase {
  @MainActor func testLocalStorageReviewAndAnonymousCandidates() async throws {
    let fm = FileManager.default
    let folder = URL(fileURLWithPath: "/private/tmp/reclaim-" + UUID().uuidString)
    defer { try? fm.removeItem(at: folder) }
    for name in ["node_modules", "dist", "logs"] {
      let path = folder.appendingPathComponent(name)
      try fm.createDirectory(at: path, withIntermediateDirectories: true)
      try Data(repeating: 1, count: 8192).write(to: path.appendingPathComponent("private-file"))
    }
    let model = Monitor()
    let root = Root(path: folder.path, exclusions: ["logs"])
    model.roots = [root]
    XCTAssertTrue(model.reclaim.candidates(model: model).isEmpty)
    let scan = try await ReclaimScan.inspect([root], home: nil)
    model.reclaim.scan = scan
    XCTAssertEqual(Set(scan.locations.map(\.category)), [.build, .dependencies])
    XCTAssertFalse(scan.locations.contains { $0.build != nil })
    let rows = model.reclaim.candidates(model: model)
    XCTAssertEqual(rows.count, 2)
    let payload = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
    for privateName in [folder.lastPathComponent, "node_modules", "private-file", "dist", "/private"] {
      XCTAssertFalse(payload.contains(privateName))
    }
    model.roots = []
    XCTAssertTrue(model.reclaim.candidates(model: model).isEmpty)
    XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent("logs/private-file").path))
  }

  func testNestedEstimatesCountOnlyOnce() {
    let items = [
      ReclaimLocation(category: .worktrees, path: "/checkout", bytes: 1024, modified: nil),
      ReclaimLocation(category: .build, path: "/checkout/build", bytes: 512, modified: nil),
      ReclaimLocation(category: .logs, path: "/checkout-2/logs", bytes: 128, modified: nil),
    ]
    XCTAssertEqual(ReclaimScan.total(items), 1152)
  }
}
