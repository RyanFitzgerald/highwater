import XCTest

@testable import HighwaterCore

final class MeasurementTests: XCTestCase {
  func testUnits() {
    XCTAssertEqual(Measure.bytes(nil), "—")
    XCTAssertEqual(Measure.bytes(-1_048_576, signed: true), "−1 MiB")
    XCTAssertEqual(Measure.bytes(1_610_612_736, signed: true), "+1.5 GiB")
    XCTAssertFalse(Measure.contains("/src/app-old", root: "/src/app"))
  }
  func testWindow() {
    var series = Series()
    let now = Date()
    series.record(100, at: now.addingTimeInterval(-301))
    series.record(98, at: now.addingTimeInterval(-10))
    XCTAssertEqual(series.delta(.recent, now: now), -2)
    XCTAssertEqual(series.delta(.mark, now: now, mark: 50), 48)
    XCTAssertNil(series.delta(.mark, now: now))
    series.record(220, at: now, epoch: 1)
    XCTAssertEqual(series.delta(.recent, now: now), 0)
  }
  func testReveal() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createSymbolicLink(
      atPath: root.appendingPathComponent("alias").path, withDestinationPath: "/")
    XCTAssertEqual(Measure.revealable("gone", root: root)?.path, root.path)
    XCTAssertEqual(Measure.revealable("alias", root: root)?.path, root.path)
    XCTAssertNil(Measure.revealable("../", root: root))
  }
}
