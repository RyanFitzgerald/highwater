import AppKit
import SwiftUI
import XCTest

@testable import Highwater

final class LiveDiskTests: XCTestCase {
  @MainActor func testLiveDiskInPopover() async throws {
    let fm = FileManager.default
    let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    try fm.createDirectory(at: url, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: url) }
    let log = url.appendingPathComponent("test.log")
    try Data().write(to: log)
    let file = try FileHandle(forWritingTo: log)
    defer { try? file.close() }
    let model = Monitor()
    let root = Root(path: url.path)
    model.roots = [root]
    model.active = true
    model.connectDisk(inMemory: true)
    model.applyRoots(save: false)
    defer { model.shutdown() }
    let view = NSHostingView(rootView: Popover(model: model))
    func wait(_ bytes: Int64) async throws {
      let start = ProcessInfo.processInfo.systemUptime
      while model.delta(root) != bytes && ProcessInfo.processInfo.systemUptime - start < 10 {
        try await Task.sleep(for: .milliseconds(100))
      }
      XCTAssertEqual(model.delta(root), bytes, model.states[root.id]?.reason ?? "")
      XCTAssertEqual(view.fittingSize.width, 400, accuracy: 1)
      print("Disk sample latency in seconds", ProcessInfo.processInfo.systemUptime - start)
    }
    try await wait(0)
    try file.write(contentsOf: Data(repeating: 7, count: 65536))
    try file.synchronize()
    var info = stat()
    XCTAssertEqual(lstat(log.path, &info), 0)
    let expected = Int64(info.st_blocks) * 512
    XCTAssertGreaterThan(expected, 0)
    try await wait(expected)
    try file.truncate(atOffset: 0)
    try file.synchronize()
    try await wait(0)
  }
}
