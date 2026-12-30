import CoreFoundation
import Foundation

/// One process per client. No web listener, executable arguments, or file access tools.
struct MCPServer {
  typealias JSON = [String: Any]
  private enum Phase { case new, initializing, ready }
  private var phase = Phase.new
  private let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
  var query: (AgentRequest) -> AgentReply = { Wire.agentRequest($0) }

  private static let eventsURI = "highwater://events"
  private var subscribed = false
  private var cursor: String?
  private var lastError: Bool?

  // One resource per stdio client. The app owns the bounded event log and cursor.
  // Notify only on change. Clients can always resume with highwater_events.
  mutating func checkEvents() -> JSON? {
    guard subscribed else { return nil }
    let reply = query(AgentRequest(tool: .events, cursor: cursor))
    let body = reply.structuredContent
    let changed = lastError != reply.isError || (!reply.isError && (
      (body["nextCursor"] as? String) != cursor || body["gap"] as? Bool == true))
    lastError = reply.isError
    if !reply.isError { cursor = body["nextCursor"] as? String }
    guard changed else { return nil }
    return ["jsonrpc": "2.0", "method": "notifications/resources/updated",
            "params": ["uri": Self.eventsURI]]
  }

  private func integer(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
      return nil
    }
    return number as? Int
  }

  private func error(_ id: Any, _ code: Int, _ message: String) -> JSON {
    ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message] as JSON]
  }

  mutating func reply(_ data: Data) -> JSON? {
    guard let decoded = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
    else {
      return error(NSNull(), -32700, "Parse error")
    }
    guard let request = decoded as? JSON, request["jsonrpc"] as? String == "2.0",
      let method = request["method"] as? String
    else { return error(NSNull(), -32600, "Invalid request") }
    guard let id = request["id"] else {
      if method == "notifications/initialized" && phase == .initializing { phase = .ready }
      return nil
    }
    guard id is String || integer(id) != nil else { return error(NSNull(), -32600, "Invalid id") }
    guard let params = (request["params"] ?? JSON()) as? JSON else {
      return error(id, -32602, "Invalid params")
    }
    let result: JSON
    switch method {
    case "initialize":
      guard phase == .new, let version = params["protocolVersion"] as? String else {
        return error(id, -32602, "Expected a single initialize request with protocolVersion")
      }
      phase = .initializing
      result = [
        "protocolVersion": versions.contains(version) ? version : versions[0],
        "serverInfo": ["name": "highwater", "version": "0.1.0"],
        "capabilities": ["tools": ["listChanged": false], "resources": ["subscribe": true, "listChanged": false]],
        "instructions":
          "Read local measurements. Check coverage and timestamps before drawing conclusions. Missing values are unknown. Check request status before assuming any change took effect.",
      ]
    case "ping": result = [:]
    case _ where phase != .ready: return error(id, -32002, "Server not initialized")
    case "tools/list":
      result = ["tools": AgentRequest.Tool.allCases.map(\.definition)]
    case "resources/list":
      result = ["resources": [["uri": Self.eventsURI, "name": "Highwater events", "mimeType": "application/json"]]]
    case "resources/templates/list": result = ["resourceTemplates": []]
    case "resources/subscribe", "resources/unsubscribe", "resources/read":
      guard params["uri"] as? String == Self.eventsURI else { return error(id, -32002, "Unknown resource") }
      if method == "resources/read" {
        let reply = query(AgentRequest(tool: .events))
        guard !reply.isError,
          let encoded = try? JSONSerialization.data(withJSONObject: reply.structuredContent)
        else { return error(id, -32001, "Events unavailable") }
        result = ["contents": [["uri": Self.eventsURI, "mimeType": "application/json",
                                 "text": String(decoding: encoded, as: UTF8.self)]]]
      } else {
        subscribed = method == "resources/subscribe"
        lastError = nil
        cursor = nil
        result = [:]
      }
    case "tools/call":
      guard let name = params["name"] as? String, let tool = AgentRequest.Tool(rawValue: name),
        let args = (params["arguments"] ?? JSON()) as? JSON, let input = AgentRequest.parse(tool, arguments: args)
      else { return error(id, -32602, "Unknown tool or invalid arguments") }
      let reply = query(input)
      result = ["content": [["type": "text", "text": reply.text]], "isError": reply.isError,
                "structuredContent": reply.structuredContent]
    default: return error(id, -32601, "Method not found")
    }
    return ["jsonrpc": "2.0", "id": id, "result": result]
  }

  mutating func run() -> Never {
    signal(SIGPIPE, SIG_IGN)
    var line = Data()
    var tooLong = false
    var nextCheck: TimeInterval = 0
    func send(_ json: JSON) throws {
      var output = try JSONSerialization.data(withJSONObject: json, options: .withoutEscapingSlashes)
      output.append(10)
      try FileHandle.standardOutput.write(contentsOf: output)
    }
    do {
      while true {
        if subscribed {
          let now = ProcessInfo.processInfo.systemUptime
          if now >= nextCheck {
            if let notice = checkEvents() { try send(notice) }
            nextCheck = now + 5
          }
          var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
          let ready = poll(&input, 1, Int32(max(0, nextCheck - now) * 1000))
          if ready == 0 || (ready < 0 && errno == EINTR) { continue }
          if ready < 0 { exit(1) }
        }
        let chunk = FileHandle.standardInput.availableData
        if chunk.isEmpty { exit(0) }
        for byte in chunk {
          if byte != 10 {
            if line.count < 65536 { line.append(byte) } else { tooLong = true }
            continue
          }
          let response = tooLong ? error(NSNull(), -32600, "Frame too large") : reply(line)
          line.removeAll(keepingCapacity: true)
          tooLong = false
          if let response { try send(response) }
        }
      }
    } catch { exit(1) }
  }
}
