import AppKit
import RunKit
import XCTest

@testable import Highwater

final class SessionTests: XCTestCase {
  @MainActor func testConcurrentSessions() async throws {
    let model = Monitor()
    model.active = true
    model.safety.notifications = false
    let parent = URL(fileURLWithPath: "/private/tmp/hw-concurrent-" + UUID().uuidString)
    let fm = FileManager.default
    var tasks = [Process]()
    var pipes = [Pipe]()
    defer {
      for pipe in pipes { try? pipe.fileHandleForWriting.close() }
      model.shutdown()
      try? fm.removeItem(at: parent)
    }
    let folders = ["checkout", "worktree"].map { parent.appendingPathComponent($0) }
    for folder in folders { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    model.roots = folders.map { Root(path: $0.path) }
    model.sessions.begin(model)
    model.applyRoots(save: false)
    for folder in [folders[0], folders[1], folders[0]] {
      let task = Process()
      let pipe = Pipe()
      task.executableURL = model.sessions.helper
      task.arguments = ["run", "--", "/bin/cat"]
      task.currentDirectoryURL = folder
      task.environment = ["HW_TEST_INSTANCE": try XCTUnwrap(model.sessions.instance).uuidString]
      task.standardInput = pipe
      task.standardOutput = FileHandle.nullDevice
      try task.run()
      tasks.append(task)
      pipes.append(pipe)
      try pipe.fileHandleForWriting.write(contentsOf: Data(repeating: 3, count: 4096))
    }
    try await Task.sleep(for: .milliseconds(500))
    await model.workers.sample(model, force: true)
    let rows = model.sessions.rows
    XCTAssertEqual(rows.count, 3)
    XCTAssertEqual(Set(rows.map(\.root.pid)), Set(tasks.map(\.processIdentifier)))
    XCTAssertEqual(rows.map { $0.overlaps.count }.sorted(), [0, 1, 1])
    XCTAssertEqual(rows.filter { $0.projectID == model.roots[0].id }.count, 2)
    XCTAssertTrue(rows.allSatisfy { $0.state == .running && $0.peakMemoryBytes != nil })
    let access = model.agentAccess
    access.configure(.review, save: false)
    let project = model.roots[0].id
    let listing = access.answer(
      AgentRequest(tool: .workers, project: project), current: nil, model: model)
    XCTAssertFalse(listing.isError)
    XCTAssertFalse(listing.text.contains("cat"))
    let payload = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: Data(listing.text.utf8)) as? [String: Any])
    let workers = try XCTUnwrap(payload["rows"] as? [[String: Any]])
    XCTAssertEqual(workers.count, 2)
    let token = try XCTUnwrap(workers.first?["worker"] as? String)
    let wrongProject = AgentRequest(
      tool: .propose, project: model.roots[1].id, action: .stop, worker: token)
    XCTAssertTrue(access.answer(wrongProject, current: nil, model: model).isError)
    let request = AgentRequest(tool: .propose, project: project, action: .stop, worker: token)
    XCTAssertFalse(access.answer(request, current: nil, model: model).isError)
    XCTAssertEqual(access.pending?.request, request)
    XCTAssertNil(model.sessions.review)
    XCTAssertTrue(tasks.allSatisfy(\.isRunning))
    let pending = try XCTUnwrap(access.pending)
    for pipe in pipes { try pipe.fileHandleForWriting.close() }
    for task in tasks {
      task.waitUntilExit()
      XCTAssertEqual(task.terminationStatus, 0)
    }
    for _ in 0..<2 { await model.workers.sample(model, force: true) }
    XCTAssertEqual(model.sessions.rows.filter { $0.state == .ended }.count, 3)
    access.approve(pending.id, model: model)
    XCTAssertNil(model.sessions.review)
    XCTAssertNil(access.pending)
    XCTAssertTrue(access.answer(request, current: nil, model: model).isError)
  }

  @MainActor func testBundledCommand() async throws {
    let model = Monitor()
    model.active = true
    model.safety.notifications = false
    let root = URL(fileURLWithPath: "/private/tmp/highwater-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer {
      model.shutdown()
      try? FileManager.default.removeItem(at: root)
    }
    model.roots = [Root(path: root.resolvingSymlinksInPath().path)]
    model.sessions.begin(model)
    model.sessions.url = root.appendingPathComponent("runs.json")
    XCTAssertNotNil(model.sessions.server)
    model.applyRoots(save: false)
    let task = Process()
    task.executableURL = model.sessions.helper
    task.arguments = ["run", "--", "/bin/sh", "-c", "sleep 2; exit 37"]
    task.currentDirectoryURL = root
    task.environment = [
      "PATH": "/usr/bin:/bin",
      "HW_TEST_INSTANCE": try XCTUnwrap(model.sessions.instance).uuidString,
    ]
    try task.run()
    try await Task.sleep(for: .milliseconds(300))
    await model.workers.sample(model, force: true)
    XCTAssertEqual(model.sessions.rows.first?.state.rawValue, "running")
    XCTAssertNotNil(model.sessions.rows.first?.peakMemoryBytes)
    task.waitUntilExit()
    XCTAssertEqual(task.terminationStatus, 37)
    for _ in 0..<2 { await model.workers.sample(model, force: true) }
    XCTAssertEqual(model.sessions.rows.first?.state.rawValue, "ended")
  }
}
