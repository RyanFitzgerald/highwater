import Foundation
import TOMLDecoder

enum MCPClient: String, CaseIterable, Identifiable, Sendable {
  case claude = "Claude Code"
  case codex = "Codex"
  case desktop = "Claude Desktop"
  case cursor = "Cursor"
  case gemini = "Gemini CLI"
  var id: Self { self }
  var path: String {
    switch self {
    case .claude: ".claude.json"
    case .codex: ".codex/config.toml"
    case .desktop: "Library/Application Support/Claude/claude_desktop_config.json"
    case .cursor: ".cursor/mcp.json"
    case .gemini: ".gemini/settings.json"
    }
  }
  var instructions: String {
    switch self {
    case .claude, .gemini: "Start a new session and check /mcp."
    case .codex: "Start a new Codex session and check /mcp or run codex mcp list."
    case .desktop: "Quit and reopen Claude Desktop. Check Settings → Developer."
    case .cursor: "Restart Cursor and check its MCP settings."
    }
  }

  func snippet(helper: String) throws -> String {
    guard helper.hasPrefix("/"),
      !helper.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      !helper.contains("${")
    else { throw SetupError.path }
    if self == .codex {
      let command = String(decoding: try JSONEncoder().encode(helper), as: UTF8.self)
        .replacingOccurrences(of: "\\/", with: "/")
      return "[mcp_servers.highwater]\ncommand = \(command)\nargs = [\"mcp\"]\n"
    }
    let object = ["mcpServers": ["highwater": entry(helper)]]
    return String(
      decoding: try JSONSerialization.data(
        withJSONObject: object,
        options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
  }
  func entry(_ helper: String) -> [String: Any] {
    var entry: [String: Any] = ["command": helper, "args": ["mcp"]]
    if self == .claude { entry["type"] = "stdio" }
    return entry
  }
}

enum SetupError: String, LocalizedError {
  case invalid =
    "Highwater cannot safely edit this file. Check its format or copy the setup text for manual use."
  case conflict =
    "This file has a different or customized highwater server. Highwater will leave it in place."
  case path = "Move Highwater to Applications and try again."
  case inactive = "Open the installed Highwater app and enable agent access first."
  var errorDescription: String? { rawValue }
}

struct MCPPlan: Identifiable, Sendable {
  let id = UUID()
  let helper: String
  enum Action: String, Sendable {
    case add = "Add"
    case update = "Update"
    case installed = "Configured"
  }
  let action: Action
  // When the entry is already configured, the only proposed edit is explicit removal.
  let proposed: Data
  let snippet: String
  let client: MCPClient
  let file: ConfigFile

  static func preview(_ client: MCPClient, helper: String, home: URL) throws -> MCPPlan {
    let file = try ConfigFile.read(home.appendingPathComponent(client.path, isDirectory: false))
    let snippet = try client.snippet(helper: helper)
    let edit: (Action, Data)
    do {
      if client == .codex {
        edit = try toml(file.data ?? Data(), helper: helper, snippet: snippet)
      } else {
        edit = try json(file.data ?? Data("{}".utf8), helper: helper, client: client)
      }
    } catch let error as SetupError { throw error } catch { throw SetupError.invalid }  // Never put parser errors or other config values in the UI.
    return MCPPlan(
      helper: helper, action: edit.0, proposed: edit.1, snippet: snippet, client: client, file: file
    )
  }

  private static func action(old: String, helper: String) throws -> Action {
    guard old != helper else { return .installed }
    guard old.hasPrefix("/"), old.hasSuffix("/Highwater.app/Contents/Helpers/highwater") else {
      throw SetupError.conflict
    }
    return .update
  }

  private static func toml(_ data: Data, helper: String, snippet: String) throws -> (Action, Data) {
    guard let source = String(data: data, encoding: .utf8) else { throw SetupError.invalid }
    let table = try TOMLTable(source: source)
    var result = source
    var change = Action.add
    if table.contains(key: "mcp_servers") {
      let servers = try table.table(forKey: "mcp_servers")
      if servers.contains(key: "highwater") {
        let entry = try servers.table(forKey: "highwater")
        let args = try entry.array(forKey: "args")
        let old = try entry.string(forKey: "command")
        guard Set(entry.keys) == ["command", "args"], args.count == 1,
          try args.string(atIndex: 0) == "mcp"
        else { throw SetupError.conflict }
        change = try action(old: old, helper: helper)
        // Only change the exact block that this installer emits. Validate the document again below.
        let block = try MCPClient.codex.snippet(helper: old)
        guard let range = source.range(of: block, options: .literal),
          range.lowerBound == source.startIndex
            || source[source.index(before: range.lowerBound)] == "\n"
        else { throw SetupError.conflict }
        result.removeSubrange(range)
      }
    }
    if change != .installed {
      if !result.isEmpty { result += result.hasSuffix("\n") ? "\n" : "\n\n" }
      result += snippet
    }
    let checked = try TOMLTable(source: result)
    let servers =
      try checked.contains(key: "mcp_servers") ? checked.table(forKey: "mcp_servers") : nil
    if change == .installed {
      guard servers?.contains(key: "highwater") != true else { throw SetupError.conflict }
    } else {
      guard try servers?.table(forKey: "highwater").string(forKey: "command") == helper else {
        throw SetupError.invalid
      }
    }
    return (change, Data(result.utf8))
  }

  private static func json(_ data: Data, helper: String, client: MCPClient) throws -> (Action, Data)
  {
    typealias Object = [String: Any]
    guard let root = try JSONSerialization.jsonObject(with: data) as? Object else {
      throw SetupError.invalid
    }
    let bytes = [UInt8](data)
    let document = try JSONObjectRange(bytes, at: 0)
    var change = Action.add
    var output = data
    let entry = client.entry(helper)
    if let container = document.members["mcpServers"] {
      guard let servers = root["mcpServers"] as? Object else { throw SetupError.invalid }
      let group = try JSONObjectRange(bytes, at: container.value.lowerBound)
      if let existing = group.members["highwater"] {
        guard let old = servers["highwater"] as? Object, let command = old["command"] as? String,
          old["args"] as? [String] == ["mcp"],
          old["type"] == nil || old["type"] as? String == "stdio",
          Set(old.keys).isSubset(of: ["command", "args", "type"])
        else { throw SetupError.conflict }
        _ = try JSONObjectRange(bytes, at: existing.value.lowerBound)
        change = try action(old: command, helper: helper)
        if change == .installed {
          output.removeSubrange(existing.removal)
        } else {
          output.replaceSubrange(existing.value, with: try JSONObjectRange.encoded(entry))
        }
      } else {
        try group.insert("highwater", entry, level: 2, into: &output)
      }
    } else {
      try document.insert("mcpServers", ["highwater": entry], level: 1, into: &output)
    }
    guard let checked = try JSONSerialization.jsonObject(with: output) as? Object,
      let servers = checked["mcpServers"] as? Object
    else { throw SetupError.invalid }
    if change == .installed {
      guard servers["highwater"] == nil else { throw SetupError.invalid }
    } else {
      guard let inserted = servers["highwater"] as? Object,
        inserted["command"] as? String == helper,
        inserted["args"] as? [String] == ["mcp"]
      else { throw SetupError.invalid }
    }
    return (change, output)
  }
}

// Foundation validates the JSON. Locate direct members so editing one entry preserves every
// unrelated byte, including user formatting and integers beyond floating point precision.
private struct JSONObjectRange {
  struct Member {
    let value: Range<Int>
    let removal: Range<Int>
  }
  var members = [String: Member]()
  let start: Int

  init(_ bytes: [UInt8], at offset: Int) throws {
    var i = offset
    func skip() {
      while i < bytes.count && [9, 10, 13, 32].contains(bytes[i]) { i += 1 }
    }
    func stringEnd() throws {
      guard i < bytes.count, bytes[i] == 34 else { throw SetupError.invalid }
      i += 1
      while i < bytes.count {
        let c = bytes[i]
        i += 1
        if c == 34 { return }
        if c == 92 { i += 1 }
      }
      throw SetupError.invalid
    }
    skip()
    guard i < bytes.count, bytes[i] == 123 else { throw SetupError.invalid }
    i += 1
    start = i
    var comma: Int?
    while i < bytes.count {
      skip()
      if i < bytes.count && bytes[i] == 125 { return }
      let begin = i
      try stringEnd()
      let key = try JSONDecoder().decode(String.self, from: Data(bytes[begin..<i]))
      guard members[key] == nil else { throw SetupError.conflict }
      skip()
      guard i < bytes.count, bytes[i] == 58 else { throw SetupError.invalid }
      i += 1
      skip()
      let valueStart = i
      var depth = 0
      while i < bytes.count {
        let c = bytes[i]
        if c == 34 {
          try stringEnd()
          continue
        }
        if depth == 0 && (c == 44 || c == 125) { break }
        if c == 123 || c == 91 { depth += 1 }
        if c == 125 || c == 93 { depth -= 1 }
        i += 1
      }
      guard i < bytes.count else { throw SetupError.invalid }
      let next = bytes[i] == 44
      var end = i
      while end > valueStart && [9, 10, 13, 32].contains(bytes[end - 1]) { end -= 1 }
      let removal = next ? begin..<(i + 1) : (comma ?? begin)..<end
      members[key] = Member(value: valueStart..<end, removal: removal)
      if !next { return }
      comma = i
      i += 1
    }
    throw SetupError.invalid
  }

  static func encoded(_ value: [String: Any]) throws -> Data {
    try JSONSerialization.data(
      withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
  }
  func insert(_ key: String, _ value: [String: Any], level: Int, into output: inout Data) throws {
    let indent = String(repeating: "  ", count: level)
    var addition = Data("\n\(indent)\"\(key)\": ".utf8)
    addition.append(try Self.encoded(value))
    addition.append(contentsOf: members.isEmpty ? "\n".utf8 : ",".utf8)
    output.insert(contentsOf: addition, at: start)
  }
}
