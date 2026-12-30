import AppKit
import XCTest

@testable import Highwater

final class LoadTests: XCTestCase {
  @MainActor func testLogStreams() async throws {
    let full = ProcessInfo.processInfo.environment["HW_APPEND_FULL"] == "1"
    let count = full ? 300 : 4
    let block = Data(repeating: 0x59, count: full ? 1 << 20 : 4096)
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let roots = ["open", "close"].map { Root(id: $0, path: temp.appendingPathComponent($0).path) }
    let files = roots.map { URL(fileURLWithPath: $0.path).appendingPathComponent("test.log") }
    let model = Monitor()
    model.active = true
    model.safety.notifications = false
    defer {
      model.shutdown()
      try? fm.removeItem(at: temp)
    }
    for file in files {
      try fm.createDirectory(
        at: file.deletingLastPathComponent().appendingPathComponent("clean"),
        withIntermediateDirectories: true)
      try Data(repeating: 7, count: 4096).write(to: file)
    }
    let held = try FileHandle(forWritingTo: files[0])
    defer { try? held.close() }
    try held.seekToEnd()
    model.roots = roots
    model.connectDisk(inMemory: true)
    model.applyRoots(save: false)
    for _ in 0..<100 {
      if roots.allSatisfy({ model.states[$0.id]?.available == true }) { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertTrue(roots.allSatisfy { model.states[$0.id]?.available == true })
    let start = ProcessInfo.processInfo.systemUptime
    var expected = [[(Int64, Double)]](repeating: [], count: 2)
    var delays = [[Double]](repeating: [], count: 2)
    var writes = 0
    while delays.contains(where: { $0.count < count }) {
      let now = ProcessInfo.processInfo.systemUptime
      guard now - start < Double(count) + 18 else { break }
      if writes < count && now - start >= Double(writes) {
        try held.write(contentsOf: block)
        let fd = try FileHandle(forWritingTo: files[1])
        try fd.seekToEnd()
        try fd.write(contentsOf: block)
        try fd.close()
        for i in files.indices {
          var info = stat()
          XCTAssertEqual(lstat(files[i].path, &info), 0)
          expected[i].append((info.st_blocks * 512, now))
        }
        writes += 1
      }
      for i in roots.indices {
        guard let state = model.states[roots[i].id], state.available, let value = state.total else {
          continue
        }
        while let (bytes, date) = expected[i].first, value >= bytes {
          delays[i].append(now - date)
          expected[i].removeFirst()
        }
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    for i in roots.indices {
      XCTAssertEqual(delays[i].count, count)
      guard !delays[i].isEmpty else { continue }
      let p95 = delays[i].sorted()[Int(ceil(Double(delays[i].count) * 0.95)) - 1]
      print("Append latency", roots[i].id, delays[i].count, "p95", p95, "max", delays[i].max()!)
      if full { XCTAssertLessThanOrEqual(p95, 7) }
    }
  }
}
