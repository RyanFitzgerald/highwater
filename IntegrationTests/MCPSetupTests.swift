import SwiftUI
import XCTest

@testable import Highwater

final class MCPSetupTests: XCTestCase {
  private let helper = "/Applications/Highwater.app/Contents/Helpers/highwater"
  private func home() throws -> URL {
    let url = URL(fileURLWithPath: "/private/tmp/" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(
      at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    addTeardownBlock { try FileManager.default.removeItem(at: url) }
    return url
  }
  private func fixture(_ client: MCPClient, _ source: String) throws -> URL {
    let directory = try home()
    let url = directory.appendingPathComponent(client.path)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(source.utf8).write(to: url)
    return directory
  }

  func testAllClientLocationsAndRoundTrips() throws {
    XCTAssertEqual(
      MCPClient.allCases.map(\.path),
      [
        ".claude.json", ".codex/config.toml",
        "Library/Application Support/Claude/claude_desktop_config.json", ".cursor/mcp.json",
        ".gemini/settings.json",
      ])
    let directory = try home()
    for client in MCPClient.allCases {
      let original = "/Previous Build/\"a\"/東京" + helper
      let add = try MCPPlan.preview(client, helper: original, home: directory)
      XCTAssertEqual(add.action, .add)
      XCTAssertFalse(FileManager.default.fileExists(atPath: add.file.url.path))
      XCTAssertNil(try add.file.save(add.proposed))
      let update = try MCPPlan.preview(client, helper: helper, home: directory)
      XCTAssertEqual(update.action, .update)
      let backup = try XCTUnwrap(update.file.save(update.proposed))
      XCTAssertEqual(try Data(contentsOf: backup), add.proposed)
      let same = try MCPPlan.preview(client, helper: helper, home: directory)
      XCTAssertEqual(same.action, .installed)
      XCTAssertFalse(String(decoding: same.proposed, as: UTF8.self).contains(helper))
      _ = try same.file.save(same.proposed)
      XCTAssertEqual(try MCPPlan.preview(client, helper: helper, home: directory).action, .add)
    }
  }

  func testUnrelatedJSONBytesArePreserved() throws {
    let source = #"""
      {
        "projects": { "abc": {"mcpServers":{"highwater":{"command":"project"}}}},
        "number":123456789012345678901,
        "mcpServers": { "other": {"env":{"nested":"x,[]{}\""},"args":["hi"]}},
        "account": "hidden"
      }
      """#
    let directory = try fixture(.claude, source)
    let plan = try MCPPlan.preview(.claude, helper: helper, home: directory)
    XCTAssertFalse(plan.snippet.contains("hidden"))
    XCTAssertTrue(String(decoding: plan.proposed, as: UTF8.self).contains("123456789012345678901"))
    _ = try plan.file.save(plan.proposed)
    let removal = try MCPPlan.preview(.claude, helper: helper, home: directory)
    let output = String(decoding: removal.proposed, as: UTF8.self)
    XCTAssertTrue(output.contains(#""other": {"env":{"nested":"x,[]{}\""},"args":["hi"]}"#))
    XCTAssertTrue(
      output.contains(#""projects": { "abc": {"mcpServers":{"highwater":{"command":"project"}}}}"#))
    XCTAssertTrue(output.contains(#""account": "hidden""#))
  }

  func testPreservesCodexCommentsAndOtherServers() throws {
    let source =
      "# existing\n[projects.\"/a\"]\ntrust_level = 'trusted'\n[mcp_servers.other]\ncommand = 'example'\n"
    let directory = try fixture(.codex, source)
    let plan = try MCPPlan.preview(.codex, helper: helper, home: directory)
    XCTAssertTrue(plan.proposed.starts(with: source.utf8))
    XCTAssertTrue(plan.snippet.contains("[mcp_servers.highwater]"))
    _ = try plan.file.save(plan.proposed)
    let removal = try MCPPlan.preview(.codex, helper: helper, home: directory)
    XCTAssertEqual(
      String(decoding: removal.proposed, as: UTF8.self).trimmingCharacters(in: .newlines),
      source.trimmingCharacters(in: .newlines))
  }

  func testInvalidOrCustomizedInputStaysUnchanged() throws {
    let fixtures: [(MCPClient, String)] = [
      (.codex, "[invalid\n# hidden"),
      (.codex, "[mcp_servers.'highwater']\ncommand = 'custom'\nargs = ['mcp']"),
      (.codex, "mcp_servers = { other = { command = 'first' } }"),
      (.claude, #"{"mcpServers":{"highwater":{"command":"hidden","args":["mcp"]}}}"#),
      (.claude, #"{"mcpServers":[]}"#),
      (.cursor, #"{"mcpServers":{},"mcpServers":{}}"#),
      (.desktop, "[123]"), (.gemini, "{invalid hidden"),
    ]
    for (client, text) in fixtures {
      let directory = try fixture(client, text)
      XCTAssertThrowsError(try MCPPlan.preview(client, helper: helper, home: directory)) { error in
        XCTAssertFalse(error.localizedDescription.contains("hidden"))
      }
      XCTAssertEqual(
        try Data(contentsOf: directory.appendingPathComponent(client.path)), Data(text.utf8))
    }
  }

  func testRemovalAtEndOfServerList() throws {
    let source =
      "{\"mcpServers\":{\"other\":{},\"highwater\":{\"command\":\"" + helper
      + "\",\"args\":[\"mcp\"]}}}"
    let directory = try fixture(.cursor, source)
    let edit = try MCPPlan.preview(.cursor, helper: helper, home: directory)
    XCTAssertEqual(edit.action, .installed)
    XCTAssertEqual(String(decoding: edit.proposed, as: UTF8.self), #"{"mcpServers":{"other":{}}}"#)
  }

  @MainActor func testReviewScreens() throws {
    let model = Monitor()
    model.active = true
    model.sessions.begin(model)
    defer { model.shutdown() }
    model.agentAccess.configure(.read, save: false)
    let directory = try home()
    let screens = ScreenTests(selector: #selector(ScreenTests.testOtherLayouts))
    try screens.draw(
      VStack(alignment: .leading, spacing: 16) { SettingsPage(model: model, initial: .agents) }
        .frame(width: 590).padding(20).background(Color(nsColor: .windowBackgroundColor)),
      name: "MCPSetup", dark: true)
    for client in [MCPClient.claude, .codex] {
      let plan = try MCPPlan.preview(client, helper: helper, home: directory)
      try screens.draw(
        MCPReview(plan: plan, enabled: true, apply: {}).background(
          Color(nsColor: .windowBackgroundColor)), name: "Review" + client.rawValue,
        dark: client == .codex)
    }
  }
}
