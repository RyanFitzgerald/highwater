import Foundation
import XCTest

@testable import RunKit

final class MCPTests: XCTestCase {
  func testProtocolAndToolValidation() throws {
    typealias JSON = MCPServer.JSON
    var server = MCPServer()
    var received = [AgentRequest]()
    server.query = {
      received.append($0)
      return AgentReply("ok")
    }
    func send(_ method: String, _ params: JSON = [:], notification: Bool = false) throws -> JSON? {
      var request: JSON = ["jsonrpc": "2.0", "method": method, "params": params]
      if !notification { request["id"] = "42" }
      return server.reply(try JSONSerialization.data(withJSONObject: request))
    }
    XCTAssertNotNil(server.reply(Data("oops".utf8))?["error"])
    XCTAssertNotNil(try send("tools/list")?["error"])
    let handshake = try send("initialize", ["protocolVersion": "2025-06-18"])?["result"] as? JSON
    XCTAssertEqual(handshake?["protocolVersion"] as? String, "2025-06-18")
    XCTAssertNotNil(try send("tools/list")?["error"])
    XCTAssertNil(try send("notifications/initialized", notification: true))
    XCTAssertNotNil(try send("initialize", ["protocolVersion": "2025-06-18"])?["error"])
    let tools = (try send("tools/list")?["result"] as? JSON)?["tools"] as? [JSON]
    XCTAssertEqual(
      tools?.compactMap { $0["name"] as? String }, AgentRequest.Tool.allCases.map(\.rawValue))
    let id = UUID().uuidString
    func call(_ name: String, _ args: JSON) throws -> JSON? {
      try send("tools/call", ["name": "highwater_" + name, "arguments": args])
    }
    XCTAssertNotNil(try call("inspect", [:])?["error"])
    XCTAssertNotNil(try call("overview", ["path": "/tmp"])?["error"])
    XCTAssertNotNil(try call("sessions", ["offset": false])?["error"])
    XCTAssertNotNil(try call("projects", ["offset": -1])?["error"])
    XCTAssertNotNil(try call("incidents", ["project": "invalid"])?["error"])
    XCTAssertNotNil(try call("kill", [:])?["error"])
    for value: Any in [true, 0, -1, 3, 1.5, "2", NSNull()] as [Any] {
      XCTAssertNotNil(
        try call("propose", ["action": "memory_budget", "project": id, "gib": value])?["error"])
    }
    XCTAssertNotNil(try call("propose", ["action": "add_project", "path": "/tmp"])?["error"])
    XCTAssertNotNil(
      try call("propose", ["action": "stop_worker", "project": id, "pid": 123])?["error"])
    XCTAssertNotNil(try call("propose", ["action": "stop_worker", "project": id])?["error"])
    XCTAssertNotNil(
      try call("propose", ["action": "force_quit", "project": id, "worker": id])?["error"])
    XCTAssertNotNil(
      try call("propose", ["action": "stop_worker", "project": id, "worker": "123"])?["error"])
    XCTAssertNotNil(try call("apps", ["worker": id])?["error"])
    XCTAssertEqual(received, [])
    XCTAssertNotNil(
      try call("propose", ["action": "memory_budget", "project": id, "gib": 2])?["result"])
    XCTAssertEqual(received, [AgentRequest(tool: .propose, project: id, action: .memory, gib: 2)])
    XCTAssertNotNil(
      try call("propose", ["action": "stop_worker", "project": id, "worker": id])?["result"])
    XCTAssertEqual(received.last?.worker, id)
  }
}
