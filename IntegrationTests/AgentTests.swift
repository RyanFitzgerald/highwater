import AppKit
import RunKit
import SafetyKit
import XCTest

@testable import Highwater

final class AgentTests: XCTestCase {
  @MainActor func testRestoredTimelineAgreesWithCLIAndMCP() async throws {
    let model = Monitor()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      model.shutdown()
      try? FileManager.default.removeItem(at: folder)
    }
    let url = folder.appendingPathComponent("history.sqlite")
    let start = Date(timeIntervalSince1970: 1_798_555_320)
    var incident = HistoryEvent(.alert, at: start)
    incident.family = .pressure
    incident.startedAt = start
    incident.peakAt = start
    incident.memoryBytes = 43_700_000_000
    incident.recoveredAt = start.addingTimeInterval(240)
    let subject = UUID()
    var survivors = HistoryEvent(
      .remainingWorkers, at: start.addingTimeInterval(720), subject: subject)
    survivors.workers = 2
    do {
      let store = try HistoryStore(url: url)
      try store.recordEvents([
        incident, HistoryEvent(.recovery, at: start.addingTimeInterval(240)),
        HistoryEvent(.runEnded, at: start.addingTimeInterval(600), subject: subject), survivors,
      ])
    }
    let restored = try HistoryStore(url: url).events()
    model.flight.restore(restored, journal: model.safety.journal)
    model.active = true
    model.agentAccess.configure(.read, save: false)
    model.sessions.begin(model)
    let instance = try XCTUnwrap(model.sessions.instance)
    typealias JSON = [String: Any]
    func invoke(_ arguments: [String], input: String = "") async throws -> Data {
      let helper = Process()
      helper.executableURL = model.sessions.helper
      helper.environment = ["HW_TEST_INSTANCE": instance.uuidString]
      helper.arguments = arguments
      let stdin = Pipe()
      let stdout = Pipe()
      helper.standardInput = stdin
      helper.standardOutput = stdout
      try helper.run()
      try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
      try stdin.fileHandleForWriting.close()
      let output = await Task.detached { stdout.fileHandleForReading.readDataToEndOfFile() }.value
      helper.waitUntilExit()
      XCTAssertEqual(helper.terminationStatus, 0)
      return output
    }
    let cliData = try await invoke(["query", "timeline", "--json"])
    let cli = try XCTUnwrap(JSONSerialization.jsonObject(with: cliData) as? JSON)
    let frames = """
      {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}
      {"jsonrpc":"2.0","method":"notifications/initialized"}
      {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"highwater_timeline"}}
      """
    let output = try await invoke(["mcp"], input: frames + "\n")
    let last = try XCTUnwrap(output.split(separator: 10).last)
    let response = try XCTUnwrap(JSONSerialization.jsonObject(with: last) as? JSON)
    let result = try XCTUnwrap(response["result"] as? JSON)
    let mcp = try XCTUnwrap(result["structuredContent"] as? JSON)
    let rows = try XCTUnwrap(cli["rows"] as? [JSON])
    XCTAssertEqual(rows as NSArray, mcp["rows"] as? NSArray)
    XCTAssertEqual(rows as NSArray, model.flight.events() as NSArray)
    XCTAssertEqual(rows.first?["kind"] as? String, "gap")
    XCTAssertEqual(rows.last?["peakBytes"] as? Int64, 43_700_000_000)
    XCTAssertEqual(rows.last?["durationSeconds"] as? Double, 240)
    XCTAssertEqual(
      rows.first { $0["kind"] as? String == "remainingWorkers" }?["workers"] as? Int, 2)
    XCTAssertFalse(String(decoding: output, as: UTF8.self).contains(folder.path))
  }

  @MainActor func testSixClientsShareOneReviewQueue() async throws {
    let model = Monitor()
    model.active = true
    model.sessions.begin(model)
    defer { model.shutdown() }
    let instance = try XCTUnwrap(model.sessions.instance)
    let access = model.agentAccess
    access.configure(.review, save: false)
    let requests = (0..<6).map { _ in UUID() }
    var clients: [(Process, Pipe, Pipe)] = []
    defer {
      for (client, input, _) in clients {
        try? input.fileHandleForWriting.close()
        if client.isRunning { client.terminate() }
      }
    }
    for id in requests {
      let client = Process()
      let input = Pipe()
      let output = Pipe()
      client.executableURL = model.sessions.helper
      client.arguments = ["mcp"]
      client.environment = ["HW_TEST_INSTANCE": instance.uuidString]
      client.standardInput = input
      client.standardOutput = output
      try client.run()
      clients.append((client, input, output))
      let messages = """
        {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"test","version":"1"},"capabilities":{}}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"highwater_preflight","arguments":{"workers":4}}}
        {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"highwater_events"}}
        {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"highwater_cleanup_review","arguments":{"requestID":"\(id.uuidString)"}}}
        """
      try input.fileHandleForWriting.write(contentsOf: Data((messages + "\n").utf8))
    }
    for _ in 0..<150 where access.waiting.count < 5 {
      try await Task.sleep(for: .milliseconds(30))
    }
    XCTAssertEqual(access.waiting.count, 5)
    let ordered = [try XCTUnwrap(access.pending)] + access.waiting
    XCTAssertEqual(Set(ordered.compactMap { $0.request.clientID }).count, 6)
    XCTAssertEqual(Set(ordered.map(\.id)), Set(requests))
    for item in ordered.prefix(3) {
      XCTAssertEqual(access.pending?.id, item.id)
      access.discard()
      XCTAssertEqual(access.receipts[item.id]?.status, "declined")
    }
    access.configure(.read, save: false)
    XCTAssertNil(access.pending)
    XCTAssertTrue(access.waiting.isEmpty)
    for item in ordered.dropFirst(3) { XCTAssertEqual(access.receipts[item.id]?.status, "revoked") }
    for (i, entry) in clients.enumerated() {
      let (client, input, output) = entry
      let check = """
        {"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"highwater_request_status","arguments":{"requestID":"\(requests[i].uuidString)"}}}
        {"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"highwater_request_status","arguments":{"requestID":"\(requests[(i+1)%6].uuidString)"}}}
        """
      try input.fileHandleForWriting.write(contentsOf: Data((check + "\n").utf8))
      try input.fileHandleForWriting.close()
      let data = await Task.detached { output.fileHandleForReading.readDataToEndOfFile() }.value
      client.waitUntilExit()
      XCTAssertEqual(client.terminationStatus, 0)
      let lines = data.split(separator: 10)
      XCTAssertEqual(lines.count, 6)
      guard lines.count == 6 else { continue }
      XCTAssertTrue(
        String(decoding: lines[4], as: UTF8.self).contains(
          access.receipts[requests[i]]?.status ?? "missing"))
      XCTAssertTrue(String(decoding: lines[5], as: UTF8.self).contains("unknown_request"))
    }
  }

  @MainActor func testBundledMCP() async throws {
    let model = Monitor()
    model.active = true
    model.safety.notifications = false
    let folder = URL(fileURLWithPath: "/private/tmp/private-project-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer {
      model.shutdown()
      try? FileManager.default.removeItem(at: folder)
    }
    let root = Root(path: folder.path)
    model.roots = [root]
    model.states[root.id] = ProjectState(
      total: 123456, health: "Live",
      changes: [FolderDelta(id: "secret-folder", date: Date(), bytes: 2031)])
    model.sessions.begin(model)
    model.applyRoots(save: false)
    let instance = try XCTUnwrap(model.sessions.instance)
    let access = model.agentAccess
    XCTAssertTrue(access.answer(AgentRequest(tool: .overview), current: nil, model: model).isError)
    access.configure(.read, save: false)
    XCTAssertTrue(access.answer(AgentRequest(tool: .apps), current: nil, model: model).isError)
    model.workers.applications = .sampleData(projects: [root])
    access.shareApps = true
    let apps = access.answer(AgentRequest(tool: .apps), current: nil, model: model)
    XCTAssertFalse(apps.isError)
    XCTAssertTrue(apps.text.contains("Claude Code"))
    XCTAssertFalse(apps.text.contains("private-project"))
    XCTAssertFalse(apps.text.contains("Orca Helper"))
    XCTAssertFalse(apps.text.contains("pid"))
    access.configure(.off, save: false)
    XCTAssertFalse(access.shareApps)
    access.configure(.read, save: false)
    let budget = AgentRequest(tool: .propose, project: root.id, action: .memory, gib: 2)
    XCTAssertTrue(access.answer(budget, current: nil, model: model).isError)
    XCTAssertNil(access.pending)
    access.configure(.review, save: false)
    let task = Process()
    task.executableURL = model.sessions.helper
    task.arguments = ["mcp"]
    task.currentDirectoryURL = folder
    task.environment = ["HW_TEST_INSTANCE": instance.uuidString]
    let input = Pipe()
    let output = Pipe()
    task.standardInput = input
    task.standardOutput = output
    try task.run()
    let frames = """
      {"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"test","version":"1"},"capabilities":{}}}
      {"jsonrpc":"2.0","method":"notifications/initialized"}
      {"jsonrpc":"2.0","id":1,"method":"tools/list"}
      {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"highwater_overview"}}
      {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"highwater_projects"}}
      {"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"highwater_inspect","arguments":{"project":"\(root.id)"}}}
      {"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"highwater_sessions"}}
      {"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"highwater_incidents"}}
      {"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"highwater_propose","arguments":{"action":"memory_budget","project":"\(root.id)","gib":2}}}
      """
    try input.fileHandleForWriting.write(contentsOf: Data((frames + "\n").utf8))
    try input.fileHandleForWriting.close()
    let data = await Task.detached { output.fileHandleForReading.readDataToEndOfFile() }.value
    task.waitUntilExit()
    XCTAssertEqual(task.terminationStatus, 0)
    let lines = data.split(separator: 10)
    XCTAssertEqual(lines.count, 8)
    let raw = String(decoding: data, as: UTF8.self)
    XCTAssertFalse(raw.contains("private-project"))
    XCTAssertFalse(raw.contains("secret-folder"))
    typealias JSON = [String: Any]
    for (id, line) in lines.enumerated() {
      let response = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line)) as? JSON)
      XCTAssertEqual(response["id"] as? Int, id)
      let result = try XCTUnwrap(response["result"] as? JSON)
      if id < 2 { continue }
      let text = try XCTUnwrap((result["content"] as? [JSON])?.first?["text"] as? String)
      XCTAssertEqual(result["isError"] as? Bool, false, text)
      let content = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSON)
      if id == 2 { XCTAssertEqual(content["currentProject"] as? String, root.id) }
      if id == 4 { XCTAssertEqual(content["topFolderChanges5mBytes"] as? [Int], [2031]) }
    }
    XCTAssertNil(model.roots.first?.memoryLimit)
    let pending = try XCTUnwrap(access.pending)
    XCTAssertEqual(pending.request.tool, budget.tool)
    XCTAssertEqual(pending.request.action, budget.action)
    XCTAssertEqual(pending.request.project, budget.project)
    XCTAssertEqual(pending.request.gib, budget.gib)
    XCTAssertNotNil(pending.request.clientID)
    XCTAssertNil(pending.request.verifiedRunID)
    XCTAssertTrue(
      access.answer(AgentRequest(tool: .propose, action: .mark), current: nil, model: model).isError
    )
    access.approve(UUID(), model: model)
    XCTAssertNil(model.roots.first?.memoryLimit)
    access.approve(pending.id, model: model)
    XCTAssertEqual(model.roots.first?.memoryLimit, 2 << 30)
    XCTAssertNil(access.pending)
    let disk = AgentRequest(tool: .propose, project: root.id, action: .disk, gib: 4)
    XCTAssertFalse(access.answer(disk, current: nil, model: model).isError)
    let stale = try XCTUnwrap(access.pending)
    access.configure(.read, save: false)
    access.approve(stale.id, model: model)
    XCTAssertNil(model.roots.first?.diskLimit)
    model.demo = true
    XCTAssertTrue(access.answer(AgentRequest(tool: .overview), current: nil, model: model).isError)
  }
}

extension AgentTests {
  @MainActor func testClientCost() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["HW_MCP_COST"] == "1")
    let model = Monitor()
    model.active = true
    model.sessions.begin(model)
    defer { model.shutdown() }
    let instance = try XCTUnwrap(model.sessions.instance)
    let helper = model.sessions.helper
    model.agentAccess.configure(.read, save: false)
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Scripts/Benchmarks/clients.py")
    let probe = Process()
    probe.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    probe.arguments = ["-B", script.path, helper.path]
    probe.environment = ["HW_TEST_INSTANCE": instance.uuidString, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    // Do not add periodic wakeups to the process under measurement.
    let timeout = Task {
      try await Task.sleep(for: .seconds(120))
      if probe.isRunning { probe.terminate() }
    }
    defer { timeout.cancel() }
    let result: Int32 = try await withCheckedThrowingContinuation { continuation in
      probe.terminationHandler = { child in
        continuation.resume(returning: child.terminationStatus)
      }
      do { try probe.run() } catch {
        probe.terminationHandler = nil
        continuation.resume(throwing: error)
      }
    }
    XCTAssertEqual(result, 0)
  }
}
