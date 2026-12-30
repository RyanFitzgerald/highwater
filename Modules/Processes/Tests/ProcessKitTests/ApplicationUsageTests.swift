import Foundation
import Testing

@testable import ProcessKit

private struct Fixture {
  let session = UUID()
  let app = ApplicationRoot(pid: 10, identifier: ApplicationUsage.orca, name: "Orca")
  let other = ApplicationRoot(pid: 20, identifier: "com.t3tools.t3code", name: "T3 Code")
  func row(
    _ pid: Int32, _ parent: Int32, _ name: String, _ memory: Int64? = 1, tty: UInt32? = nil,
    devices: [UInt32] = [], detached: Bool = false, start: UInt64 = 10,
    realUID: UInt32 = 501, effectiveUID: UInt32 = 501, executableID: String? = "id"
  ) -> Reading {
    var identity = ProcessIdentity(
      id: ProcessInstanceID(
        sessionID: session, pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent,
      name: name, executableID: executableID, realUID: realUID, effectiveUID: effectiveUID,
      isSharedLauncher: Ownership.shared(name), directoryProjectID: nil, directoryAvailable: true,
      directoryAmbiguous: false)
    identity.terminal = tty
    identity.hostedDevices = devices
    identity.detachedOrcaHost = detached
    return Reading(identity: identity, bytes: memory, cpu: Counter(user: 0, system: 0))
  }
  func samples(_ rows: [Reading], registrations: [ProcessRegistration] = []) -> [ProcessSample] {
    var engine = Engine()
    return engine.update(
      Census(rows: rows, listed: Set(rows.map(\.id.pid)), complete: true),
      scopes: registrations.isEmpty ? [] : [ProcessProject(id: "p", path: "/p")],
      registrations: registrations, date: Date(),
      now: 100, descriptors: { _ in nil }
    ).processes
  }
}

@Test func hostAndAgentPartitionsAreIndependentOfProjectPermission() throws {
  let f = Fixture()
  let rows = f.samples([
    f.row(10, 1, "Orca", 100), f.row(11, 10, "Orca Helper", 20),
    f.row(12, 1, "Orca Agents", 10, detached: true),
    f.row(13, 12, "orca-terminal-host", 5, devices: [7, 7, 8], detached: true),
    f.row(14, 300, "zsh", 2, tty: 7), f.row(15, 14, "claude", 30, tty: 7),
    f.row(16, 15, "node", 60), f.row(17, 301, "zsh", 3, tty: 8),
    f.row(20, 1, "T3 Code", 200), f.row(21, 20, "claude", 40), f.row(22, 21, "node", 15),
    f.row(23, 21, "ChatGPT", 4), f.row(24, 23, "ChatGPT Helper", 6),
    f.row(25, 1, "codex", 40), f.row(26, 1, "node", 1024),
  ])
  let grouped = ApplicationUsage(
    samples: rows,
    roots: [f.app, f.other, ApplicationRoot(pid: 23, identifier: "chat", name: "ChatGPT")])
  let orca = try #require(grouped.apps.first { $0.name == "Orca" })
  #expect(orca.total.bytes == 230)
  #expect(orca.application.bytes == 135)
  #expect(orca.agents.bytes == 90)
  #expect(orca.terminals.bytes == 5)
  #expect(orca.terminalCount == 2)
  #expect(orca.members.filter(\.viaTerminal).count == 4)
  #expect(grouped.apps.first { $0.name == "ChatGPT" }?.total.bytes == 10)
  #expect(grouped.agents.first { $0.name == "Claude Code" }?.total.bytes == 145)
  #expect(grouped.agents.first { $0.name == "Codex" }?.total.bytes == 40)
  #expect(grouped.sessions.map { $0.id.pid } == [15, 21, 25])
  #expect(grouped.sessions.map(\.host) == ["Orca", "T3 Code", "Codex"])
  #expect(grouped.sessions.map(\.total.bytes) == [90, 55, 40])
  let ids = grouped.apps.flatMap { $0.members.map(\.id) }
  #expect(Set(ids).count == ids.count)
  #expect(ids.count == rows.count - 1)
  #expect(rows.allSatisfy { $0.projectID == nil && $0.runID == nil })
}

@Test func independentSessionsUseOnlyTheirOwnRegisteredRoot() throws {
  let f = Fixture()
  let first = f.row(11, 10, "codex", 5, tty: 7, executableID: "first")
  let second = f.row(12, 10, "codex", 40, tty: 7)
  let rows = f.samples(
    [
      f.row(10, 1, "Orca", 100), first, second, f.row(13, 11, "node", 50),
      f.row(14, 11, "claude", 10), f.row(15, 14, "node", 20),
      f.row(16, 11, "codex", 1), f.row(17, 16, "node", nil),
    ],
    registrations: [
      ProcessRegistration(id: first.id, projectID: "p", runID: "one"),
      ProcessRegistration(id: second.id, projectID: "p", runID: "two"),
    ])
  let usage = ApplicationUsage(samples: rows.reversed(), roots: [f.app])
  #expect(usage.sessions.map { $0.id.pid } == [11, 12, 14, 16])
  #expect(usage.sessions.map(\.name) == ["Codex", "Codex", "Claude Code", "Codex"])
  #expect(usage.sessions.map(\.total.bytes) == [55, 40, 30, 1])
  #expect(usage.sessions.map(\.runID) == ["one", "two", nil, nil])
  #expect(usage.sessions.first?.executableID == "first")
  #expect(usage.sessions.last?.total.partial == true)
  #expect(usage.apps.first?.total.bytes == 226)
  #expect(usage.agents.first?.total.bytes == 96)
  let members = usage.sessions.flatMap(\.members)
  #expect(members.count == 7)
  #expect(Set(members.map(\.id)).count == members.count)
  #expect(members.allSatisfy { $0.project == "p" })
  for session in usage.sessions {
    #expect(session.members.contains { $0.id == session.id })
    #expect(session.members.allSatisfy { $0.agentRoot == session.id })
  }
  let nested = try #require(rows.first { $0.id.pid == 14 })
  #expect(nested.runID == "one" && nested.evidence == .descendant)
}

@Test func oneDirectNativeChildCanShareItsLauncherSession() {
  let f = Fixture()
  let native = "codex-aarch64-apple-darwin"
  let registered = f.row(14, 11, "claude-code", 6)
  let rows = f.samples(
    [
      f.row(10, 1, "codex", 2), f.row(11, 10, "claude", 5),
      f.row(12, 10, native, 7), f.row(13, 12, "node", 10), registered,
      f.row(20, 1, "codex"), f.row(21, 20, native), f.row(22, 20, native),
    ],
    registrations: [ProcessRegistration(id: registered.id, projectID: "p", runID: "nested")])
  let usage = ApplicationUsage(samples: rows, roots: [])
  #expect(usage.sessions.map { $0.id.pid } == [10, 14, 11, 20, 21, 22])
  #expect(usage.sessions.first?.total.bytes == 19)
  #expect(usage.sessions.first?.members.map { $0.id.pid } == [13, 12, 10])
  #expect(usage.sessions.first { $0.id == registered.id }?.runID == "nested")
  #expect(usage.agents.first?.total.bytes == 22)
}

@Test func conflictingRegistrationsCannotLabelASession() {
  let f = Fixture()
  let first = f.row(10, 1, "claude")
  let worker = f.row(11, 10, "node")
  let second = f.row(20, 1, "codex")
  let rows = f.samples(
    [first, worker, second],
    registrations: [
      ProcessRegistration(id: first.id, projectID: "p", runID: "root"),
      ProcessRegistration(id: worker.id, projectID: "p", runID: "worker"),
      ProcessRegistration(id: second.id, projectID: "p", runID: "a"),
      ProcessRegistration(id: second.id, projectID: "p", runID: "b"),
    ])
  let usage = ApplicationUsage(samples: rows, roots: [])
  #expect(usage.sessions.count == 2)
  #expect(usage.sessions.allSatisfy { $0.runID == nil })

  let duplicate = f.samples(
    [first, second],
    registrations: [first, second].map { ProcessRegistration(id: $0.id, projectID: "p", runID: "shared") })
  let sessions = ApplicationUsage(samples: duplicate, roots: []).sessions
  #expect(sessions.count == 2)
  #expect(sessions.allSatisfy { $0.runID == nil })
}

@Test func unsafeParentsAndTerminalPeersDoNotJoinSessions() {
  let f = Fixture()
  let rows = f.samples([
    f.row(10, 1, "Orca", devices: [7]), f.row(11, 10, "codex", tty: 7, start: 20),
    f.row(12, 11, "node", tty: 7, start: 19),
    f.row(13, 11, "node", tty: 7, start: 21, realUID: 502),
    f.row(14, 11, "node", tty: 7, start: 21, effectiveUID: 502),
    f.row(15, 1, "node", tty: 7, start: 21),
    Fixture().row(16, 11, "node", tty: 7, start: 21),
    f.row(17, 11, "node", start: 21),
    f.row(18, 19, "claude"), f.row(19, 18, "node"),
    f.row(20, 11, "T3 Code", start: 21), f.row(21, 20, "node", start: 22),
  ])
  let usage = ApplicationUsage(samples: rows, roots: [f.app, f.other])
  #expect(usage.sessions.count == 1)
  #expect(Set(usage.sessions.flatMap(\.members).map { $0.id.pid }) == [11, 17])
  #expect(usage.apps.first { $0.id == f.app.identifier }?.members.count == 8)
  #expect(usage.agents.first { $0.name == "Claude Code" }?.total.count == 2)
  let replacement = f.samples([f.row(11, 1, "codex", start: 30)])
  #expect(ApplicationUsage(samples: replacement, roots: []).sessions.first?.id != usage.sessions.first?.id)
  #expect(ApplicationUsage(samples: rows + replacement, roots: [f.app, f.other]).sessions.isEmpty)
}

@Test func explicitSessionRootsWorkWithoutSampleMetadata() throws {
  let f = Fixture()
  let root = f.row(11, 10, "codex").id
  let worker = f.row(12, 11, "node").id
  let members = [
    AppMember(id: root, name: "codex", agent: "Codex", terminal: 7, project: nil,
              bytes: 4, cpu: 40, host: "Orca", viaTerminal: true, agentRoot: root),
    AppMember(id: worker, name: "node", agent: "Codex", terminal: nil, project: nil,
              bytes: 7, cpu: 90, host: "Orca", viaTerminal: false, agentRoot: root),
    AppMember(id: f.row(13, 1, "codex").id, name: "codex", agent: "Codex", terminal: 7,
              project: nil, bytes: 10, cpu: 2, host: "Orca", viaTerminal: true),
  ]
  let usage = ApplicationUsage(apps: [AppUsage(id: "demo", name: "Orca", pid: 10, members: members)])
  let session = try #require(usage.sessions.first)
  #expect(usage.sessions.count == 1)
  #expect(session.id == root && session.host == "Orca" && session.name == "Codex")
  #expect(session.runID == nil && session.executableID == nil)
  #expect(session.total.bytes == 11 && session.total.cpu == 130 && !session.total.partial)
  #expect(usage.agents.first?.total.bytes == 21)
}

@Test func conflictingTerminalsAndReusedParentsAreNotAttributed() {
  let f = Fixture()
  let rows = f.samples([
    f.row(10, 1, "Orca", 10, devices: [7], start: 15),
    f.row(20, 1, "T3 Code", nil, devices: [7]),
    f.row(11, 10, "child", 20, start: 12), f.row(12, 1, "claude", 50, tty: 7),
    f.row(13, 14, "node"), f.row(14, 13, "node"),
  ])
  let grouped = ApplicationUsage(samples: rows, roots: [f.app, f.other])
  #expect(grouped.apps.first { $0.name == "Orca" }?.total.bytes == 10)
  #expect(grouped.apps.first { $0.name == "T3 Code" }?.total.bytes == nil)
  #expect(grouped.apps.first { $0.name == "Claude Code" }?.total.bytes == 50)
  #expect(grouped.apps.flatMap(\.members).count == 3)
}
