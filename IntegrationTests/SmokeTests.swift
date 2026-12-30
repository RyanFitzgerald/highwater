import AppKit
import HighwaterCore
import XCTest

@testable import Highwater

final class SmokeTests: XCTestCase {
  @MainActor func testResetOnlyRemovesHighwaterFiles() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    for name in [
      "roots.json", "sessions.json", "history.sqlite", "index.sqlite", "index.sqlite-wal",
      "index.sqlite-shm", "history.sqlite-shm", "history.sqlite-wal", "unrelated.txt",
    ] {
      try Data([1]).write(to: folder.appendingPathComponent(name))
    }
    XCTAssertTrue(Monitor.removeSupportFiles(in: folder))
    XCTAssertTrue(Monitor.removeSupportFiles(in: folder))
    XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["unrelated.txt"])
  }

  @MainActor func testArtwork() throws {
    for (name, width) in [
      ("HighwaterMenu", 18), ("HighwaterMenuWarning", 22), ("HighwaterMenuCritical", 22),
    ] {
      let image = try XCTUnwrap(NSImage(named: name))
      XCTAssertEqual(image.size.width, CGFloat(width))
      XCTAssertTrue(image.isTemplate)
      let scaled = MenuArtwork.scaledSize(image.size)
      XCTAssertEqual(scaled.width, CGFloat(width) * 0.85, accuracy: 0.001)
      XCTAssertEqual(scaled.height, 15.3, accuracy: 0.001)
      let template = MenuArtwork.image(name)
      XCTAssertEqual(template.size, NSSize(width: 22, height: 18))
      XCTAssertTrue(template.isTemplate)
      XCTAssertNotNil(template.tiffRepresentation)
      XCTAssertTrue(template === MenuArtwork.image(name))
    }
  }
}
