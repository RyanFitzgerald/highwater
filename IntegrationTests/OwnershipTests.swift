import XCTest

@testable import Highwater

final class OwnershipTests: XCTestCase {
  @MainActor func testTwoLikeNamedWorkers() async throws {
    let model = Monitor()
    model.active = true
    model.safety.notifications = false
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    var children = [Process]()
    defer {
      for child in children where child.isRunning {
        child.terminate()
        child.waitUntilExit()
      }
      try? FileManager.default.removeItem(at: base)
    }
    for name in ["app", "app-old"] {
      let url = base.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      model.roots.append(Root(path: url.path))
      let child = Process()
      child.currentDirectoryURL = url
      child.executableURL = URL(fileURLWithPath: "/bin/sleep")
      child.arguments = ["20"]
      try child.run()
      children.append(child)
    }
    try await Task.sleep(for: .milliseconds(200))
    await model.workers.sample(model)
    for (child, root) in zip(children, model.roots) {
      XCTAssertEqual(
        model.workers.owned.first { $0.id.pid == child.processIdentifier }?.projectID, root.id)
      XCTAssertGreaterThan(model.states[root.id]?.currentMemory ?? 0, 0)
    }
  }
}
