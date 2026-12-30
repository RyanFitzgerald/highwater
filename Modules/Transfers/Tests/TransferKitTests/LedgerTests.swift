import Foundation
import Testing

@testable import TransferKit

private let uid: UInt32 = 501
private let mib: Int64 = 1_048_576
private let zero = TransferBytes(sentBytes: 0, receivedBytes: 0)

private func owner(
  _ pid: Int32 = 42, start: UInt64 = 400, user: UInt32 = uid,
  executable: String = "image", project: String = "web", run: String? = "A"
) -> TransferOwner {
  TransferOwner(
    pid: pid, startSeconds: start, startMicroseconds: 10, realUID: user,
    effectiveUID: user, executableID: executable, projectID: project, runID: run)
}

private struct Replay {
  var ledger = TransferLedger(uid: uid)
  var time: TimeInterval = 0
  var snapshot: TransferSnapshot {
    ledger.snapshot(state: ledger.partial ? .partial : .live, reason: nil, pid: nil, retries: 0)
  }

  mutating func tick(
    _ rows: [Int32: TransferBytes]? = [42: zero],
    _ assignments: [TransferOwner] = [owner()], complete: Bool = true,
    verify: (TransferProcess) -> Bool = { _ in true }
  ) throws {
    try ledger.update(assignments, uptime: time, complete: complete)
    try ledger.boundary(rows, at: time, date: Date(timeIntervalSince1970: time), verify: verify)
    time += 15
  }

  mutating func begin(_ assignments: [TransferOwner] = [owner()]) throws {
    try tick(nil, assignments)
    try tick([42: TransferBytes(sentBytes: Int64.max, receivedBytes: Int64.max)], assignments)
    #expect(ledger.observedAt == nil)
  }
}

@Test func controlledDeltasCountOnce() throws {
  var r = Replay()
  let owners = [
    owner(), owner(43, run: "B"), owner(44, user: 502), owner(45, project: "lib", run: nil),
  ]
  try r.begin(owners)
  for _ in 0..<2 {
    try r.tick(
      [
        42: .init(sentBytes: 100, receivedBytes: 3), 43: .init(sentBytes: 5, receivedBytes: 4),
        44: .init(sentBytes: 500 * mib, receivedBytes: 8), 45: zero,
      ], owners)
  }
  let snapshot = r.snapshot
  #expect(snapshot.runs["A"]?.total == .init(sentBytes: 200, receivedBytes: 6))
  #expect(snapshot.runs["B"]?.total == .init(sentBytes: 10, receivedBytes: 8))
  #expect(snapshot.projects["web"]?.fiveMinutes == .init(sentBytes: 210, receivedBytes: 14))
  #expect(snapshot.projects["lib"]?.total == zero)
  #expect(snapshot.alerts.isEmpty)
  #expect(snapshot.observedAt == Date(timeIntervalSince1970: 30))
}

@Test func changedIdentityOrAssignment() throws {
  for replacement in [
    [owner(start: 401)], [owner(user: 502)], [owner(executable: "other")],
    [owner(run: "B")], [owner(project: "new", run: nil)], [owner(), owner()], [],
  ] {
    var r = Replay()
    try r.tick(nil)
    try r.tick([42: zero], replacement)
    try r.tick([42: .init(sentBytes: 9, receivedBytes: 10)], replacement)
    #expect(r.snapshot.projects.values.allSatisfy { $0.total == nil })
    #expect(r.snapshot.runs.values.allSatisfy { $0.total == nil })
    #expect(r.snapshot.coverage == .partial)
  }
}

@Test func rejectTemporaryReassignmentAndStaleCensus() throws {
  var r = Replay()
  try r.tick(nil)
  try r.ledger.update([owner(run: "B")], uptime: 7, complete: true)
  try r.tick()
  try r.tick()
  #expect(r.snapshot.projects["web"]?.total == nil)
  try r.ledger.boundary([42: zero], at: 46, date: Date()) { _ in true }
  try r.ledger.boundary([42: .init(sentBytes: 10, receivedBytes: 10)], at: 61, date: Date()) { _ in
    true
  }
  #expect(r.snapshot.projects["web"]?.total == zero)
  #expect(r.snapshot.coverage == .partial)
}

@Test func verifyBeforeAttribution() throws {
  var r = Replay()
  try r.tick(nil)
  try r.tick(verify: { _ in false })
  try r.tick()
  #expect(r.snapshot.projects["web"]?.total == nil)
}

@Test func gapAndRestart() throws {
  var r = Replay()
  try r.begin()
  try r.tick([42: .init(sentBytes: 490 * mib, receivedBytes: 40)])
  r.time += 15
  #expect(throws: TransferFailure.cadence) { try r.tick() }
  r.ledger.interrupt()
  try r.begin()
  try r.tick([42: .init(sentBytes: 15 * mib, receivedBytes: 20)])
  for _ in 1..<20 { try r.tick() }
  #expect(r.snapshot.alerts.isEmpty)
  #expect(r.snapshot.runs["A"]?.total?.sentBytes == 505 * mib)
  #expect(r.snapshot.runs["A"]?.totalIsPartial == true)
  #expect(r.snapshot.runs["A"]?.fiveMinutes?.sentBytes == 15 * mib)
}

@Test func deduplicateAndRecover() throws {
  var r = Replay()
  try r.begin()
  try r.tick([42: .init(sentBytes: 100 * mib, receivedBytes: 0)])
  try r.tick([42: .init(sentBytes: 400 * mib, receivedBytes: 0)])
  for _ in 2..<19 { try r.tick() }
  #expect(r.snapshot.alerts.isEmpty)
  try r.tick()
  let alert = try #require(r.snapshot.alerts.first)
  #expect(r.snapshot.alerts.count == 1 && alert.projectID == "web" && alert.runIDs == ["A"])
  #expect(alert.sentBytes == 500 * mib)
  try r.tick()
  #expect(r.snapshot.alerts.first?.recovering == false)  // Exactly 80%.
  try r.tick()
  #expect(r.snapshot.alerts.first?.recovering == true)
  try r.tick()
  #expect(r.snapshot.alerts.isEmpty)
}

@Test func partialCoverageSuppressesAlertAndKeepsObservedTotal() throws {
  var r = Replay()
  let owners = [owner(), owner(43, run: "B")]
  try r.begin(owners)
  for _ in 0..<20 { try r.tick([42: .init(sentBytes: 30 * mib, receivedBytes: 0)], owners) }
  #expect(r.snapshot.projects["web"]?.total?.sentBytes == 600 * mib)
  #expect(r.snapshot.projects["web"]?.coverage == .partial)
  #expect(r.snapshot.runs["B"]?.total == nil)
  // The run with full coverage can alert even when the project is partial.
  #expect(r.snapshot.alerts.first?.runIDs == ["A"])
  r.ledger.endRun("A")
  #expect(r.snapshot.alerts.isEmpty)
  #expect(r.snapshot.runs["A"] == nil)
}

@Test func missingDataNeverCountsAsRecovery() throws {
  var r = Replay()
  try r.begin()
  try r.tick([42: .init(sentBytes: 500 * mib, receivedBytes: 0)])
  for _ in 1..<20 { try r.tick() }
  #expect(r.snapshot.alerts.count == 1)
  try r.tick([:])
  #expect(r.snapshot.alerts.isEmpty)
  #expect(r.snapshot.projects["web"]?.fiveMinutes == nil)
  for _ in 0..<20 { try r.tick() }
  #expect(r.snapshot.alerts.first?.recovering == true)
  try r.tick()
  #expect(r.snapshot.alerts.isEmpty)
}

@Test func arithmeticOverflow() throws {
  var r = Replay()
  try r.begin()
  try r.tick([42: .init(sentBytes: .max, receivedBytes: 0)])
  #expect(throws: TransferFailure.invalid) {
    try r.tick([42: .init(sentBytes: 1, receivedBytes: 0)])
  }
}

@Test func firstNonemptyBlockIsDropped() throws {
  var r = Replay()
  try r.tick(nil)
  try r.tick([:])
  try r.tick([42: .init(sentBytes: 900 * mib, receivedBytes: 0)])
  #expect(r.ledger.observedAt == nil)
  try r.tick()
  #expect(r.snapshot.projects["web"]?.total == zero)
}

@Test func repeatedIntervalIsInvalid() throws {
  var r = Replay()
  try r.begin()
  r.time -= 15
  #expect(throws: TransferFailure.cadence) { try r.tick() }
  #expect(r.snapshot.runs.isEmpty)
}

@Test func oneRunCannotBelongToDifferentProjects() throws {
  var r = Replay()
  let owners = [owner(), owner(43, project: "lib")]
  try r.begin(owners)
  try r.tick([42: zero, 43: zero], owners)
  #expect(r.snapshot.projects.values.allSatisfy { $0.total == nil })
  #expect(r.snapshot.runs.values.allSatisfy { $0.total == nil })
}

@Test func removeOnlyAffectedProject() throws {
  var r = Replay()
  let owners = [owner(), owner(43, project: "lib", run: "B")]
  try r.begin(owners)
  try r.tick([42: zero, 43: zero], owners)
  r.ledger.removeProject("web")
  try r.tick([42: zero, 43: .init(sentBytes: 100, receivedBytes: 0)], [owners[1]])
  #expect(r.snapshot.projects["web"] == nil && r.snapshot.runs["A"] == nil)
  #expect(r.snapshot.runs["B"]?.total?.sentBytes == 100)
  #expect(r.snapshot.runs["B"]?.totalIsPartial == false)
}

@Test func projectCanCrossThresholdWithoutOneLargeRun() throws {
  var r = Replay()
  let owners = [owner(), owner(43, run: "B")]
  try r.begin(owners)
  let bytes = TransferBytes(sentBytes: 13 * mib, receivedBytes: 100 * mib)
  for _ in 0..<20 { try r.tick([42: bytes, 43: bytes], owners) }
  let alert = try #require(r.snapshot.alerts.first)
  #expect(alert.runIDs.isEmpty)
  #expect(alert.sentBytes == 520 * mib)
  #expect(r.snapshot.runs["B"]?.total?.receivedBytes == 2000 * mib)
}

@Test func incompleteCensusPreventsAlert() throws {
  var r = Replay()
  try r.begin()
  for index in 0..<20 {
    try r.tick([42: .init(sentBytes: 30 * mib, receivedBytes: 0)], complete: index != 7)
  }
  #expect(r.snapshot.alerts.isEmpty)
  #expect(r.snapshot.projects["web"]?.total?.sentBytes == 600 * mib)
  #expect(r.snapshot.projects["web"]?.coverage == .partial)
}

@Test func downloadOnlyDoesNotAlert() throws {
  var r = Replay()
  try r.begin()
  for _ in 0..<20 { try r.tick([42: .init(sentBytes: 0, receivedBytes: 500 * mib)]) }
  #expect(r.snapshot.alerts.isEmpty)
  #expect(r.snapshot.projects["web"]?.coverage == .live)
  #expect(r.snapshot.projects["web"]?.fiveMinutes?.receivedBytes == 10_000 * mib)
}

@Test func macTrafficNeedsNeitherProjectsNorACensus() throws {
  var ledger = TransferLedger(uid: uid)
  func header(_ time: TimeInterval, _ rows: [Int32: TransferBytes]?, rejected: Int = 0) throws {
    try ledger.boundary(rows, rejectedRows: rejected, at: time, date: Date()) { _ in false }
  }
  try header(0, nil)
  try header(15, [1: .init(sentBytes: .max, receivedBytes: .max)])
  #expect(ledger.interval == nil)
  try header(
    30, [1: .init(sentBytes: 4, receivedBytes: 8), 7: .init(sentBytes: 2, receivedBytes: 10)])
  #expect(ledger.interval?.mac == TransferBytes(sentBytes: 6, receivedBytes: 18))
  #expect(ledger.interval?.seconds == 15)
  #expect(!ledger.partial)
  try header(45, [7: zero], rejected: 1)
  #expect(ledger.interval?.mac == zero)
  #expect(ledger.interval?.rejectedRows == 1 && ledger.partial)
  #expect(ledger.snapshot(state: .stale, reason: nil, pid: nil, retries: 0).interval == nil)
  try header(60, [:])
  #expect(ledger.interval == nil)
  try header(75, [7: zero])
  #expect(ledger.interval?.mac == zero)
  ledger.interrupt()
  #expect(ledger.interval == nil)
}

@Test func appObservationsNeverChangeProjectOwnershipOrAlerts() throws {
  var r = Replay()
  let members = [
    TransferAppMember(process: owner().process, appID: "editor"),
    TransferAppMember(process: owner(43).process, appID: "editor"),
    TransferAppMember(process: owner(44).process, appID: "browser"),
    TransferAppMember(process: owner(45, user: 502).process, appID: "foreign"),
  ]
  let rows: [Int32: TransferBytes] = [
    42: TransferBytes(sentBytes: 1, receivedBytes: 2),
    43: TransferBytes(sentBytes: 500 * mib, receivedBytes: 3),
    44: zero, 45: TransferBytes(sentBytes: 4, receivedBytes: 5),
  ]
  for index in 0...21 {
    let time = Double(index * 15)
    try r.ledger.update([owner()], members: members, uptime: time, complete: true)
    try r.ledger.boundary(index == 0 ? nil : rows, at: time, date: Date()) { _ in true }
  }
  let interval = try #require(r.snapshot.interval)
  #expect(interval.mac == TransferBytes(sentBytes: 500 * mib + 5, receivedBytes: 10))
  #expect(interval.apps["editor"] == TransferBytes(sentBytes: 500 * mib + 1, receivedBytes: 5))
  #expect(interval.apps["browser"] == zero)
  #expect(interval.apps["foreign"] == nil)
  #expect(r.snapshot.projects["web"]?.fiveMinutes?.sentBytes == 20)
  #expect(r.snapshot.runs["A"]?.total?.sentBytes == 20)
  #expect(r.snapshot.alerts.isEmpty)
}

@Test func appAttributionRejectsUnstableOrUnverifiedMembers() throws {
  var r = Replay()
  func member(_ pid: Int32, start: UInt64 = 400, app: String = "editor") -> TransferAppMember {
    TransferAppMember(process: owner(pid, start: start).process, appID: app)
  }
  let initial = (Int32(42)...48).map { member($0) }
  try r.ledger.update([], members: initial, uptime: 0, complete: true)
  try r.ledger.boundary(nil, at: 0, date: Date()) { _ in true }
  try r.ledger.update(
    [], members: Array(initial.dropLast()) + [member(48, app: "changed")],
    uptime: 7, complete: true)
  let end = [
    member(42), member(43, start: 401), member(44), member(45), member(45),
    member(46), member(47, app: "other"), member(48),
  ]
  try r.ledger.update([], members: end, uptime: 15, complete: true)
  try r.ledger.boundary([42: zero], at: 15, date: Date()) { $0.pid != 44 }
  // The next census cannot rewrite the endpoints of the pending block.
  try r.ledger.update([], members: [], uptime: 30, complete: true)
  let bytes = TransferBytes(sentBytes: 2, receivedBytes: 7)
  var rows = Dictionary(uniqueKeysWithValues: (Int32(42)...48).map { ($0, bytes) })
  rows.removeValue(forKey: 46)
  try r.ledger.boundary(rows, at: 30, date: Date()) { _ in false }
  #expect(r.snapshot.interval?.apps == ["editor": bytes])
  #expect(r.snapshot.interval?.partialApps.contains("editor") == true)
  #expect(r.snapshot.projects.isEmpty && r.snapshot.runs.isEmpty && r.snapshot.alerts.isEmpty)
}

@Test func invalidMacSumCannotWrap() throws {
  var r = Replay()
  try r.begin([])
  #expect(throws: TransferFailure.invalid) {
    try r.tick(
      [
        1: .init(sentBytes: .max, receivedBytes: 0),
        2: .init(sentBytes: 1, receivedBytes: 0),
      ], [])
  }
  #expect(r.ledger.interval == nil)
}
