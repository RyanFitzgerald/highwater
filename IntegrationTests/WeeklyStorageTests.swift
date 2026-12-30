import SafetyKit
import XCTest

@testable import Highwater

final class WeeklyStorageTests: XCTestCase {
  func testDailyReplacementCoverageAndExpiryAcrossDaylightSaving() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Toronto"))
    let start = try XCTUnwrap(
      calendar.date(from: DateComponents(year: 2026, month: 3, day: 6, hour: 12)))
    var week = StorageWeek()
    week.observe(10, at: start, calendar: calendar)
    week.observe(12, at: start.addingTimeInterval(60), calendar: calendar)
    XCTAssertEqual(week.days.count, 1)
    XCTAssertEqual(week.coverage, "missingBaseline")
    XCTAssertNil(week.summary["changeBytes"])
    for day in 1...7 {
      let date = try XCTUnwrap(calendar.date(byAdding: .day, value: day, to: start))
      week.observe(Int64(12 + day), at: date, calendar: calendar)
    }
    XCTAssertEqual(week.coverage, "complete")
    XCTAssertEqual(week.days.count, 7)
    XCTAssertEqual(week.change, 6)
    week.observe(nil, at: start.addingTimeInterval(15 * 86400), calendar: calendar)
    XCTAssertEqual(week.coverage, "unavailable")
    XCTAssertTrue(week.days.isEmpty)
  }

  @MainActor func testNoProjectsThenProjectGrowthAndRemoval() throws {
    let model = Monitor()
    let weekly = model.weekly
    func volume(_ bytes: Int64, id: String = "private-volume") {
      model.safety.volumes = [Capacity(id: id, name: "private-label", bytes: bytes, home: true)]
    }
    volume(900)
    weekly.start(model)
    model.clock.addTimeInterval(2 * 86400)
    volume(600)
    weekly.tick(model)
    let home = weekly.summary(project: nil)
    XCTAssertEqual(home["coveredDays"] as? Int, 2)
    XCTAssertEqual(home["changeBytes"] as? Int64, -300)
    XCTAssertEqual(home["coverage"] as? String, "partial")
    XCTAssertFalse(String(describing: home).contains("private"))
    let root = Root(path: "/private/example")
    model.roots = [root]
    model.states[root.id] = ProjectState(total: 20, health: "Live")
    weekly.tick(model)
    model.clock.addTimeInterval(86400)
    model.states[root.id]?.health = "Partial"
    model.states[root.id]?.scannedBytes = 55
    weekly.tick(model)
    XCTAssertNil(weekly.week(project: root.id).change)
    model.states[root.id] = ProjectState(total: 70, health: "Live")
    volume(750, id: "replacement")
    weekly.tick(model)
    XCTAssertNil(weekly.week(project: nil).change)
    let project = weekly.summary(project: root.id)
    XCTAssertEqual(project["changeBytes"] as? Int64, 50)
    XCTAssertTrue(JSONSerialization.isValidJSONObject(project))
    XCTAssertFalse(String(describing: project).contains(root.id))
    XCTAssertFalse(String(describing: project).contains(root.path))
    weekly.purge(root.id)
    XCTAssertTrue(weekly.week(project: root.id).days.isEmpty)
    XCTAssertEqual(weekly.week(project: nil).days.count, 1)
    weekly.clear()
    XCTAssertTrue(weekly.week(project: nil).days.isEmpty)
  }

  @MainActor func testRestoreRetainedReadingsWithoutOverwritingToday() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let model = Monitor()
    let journal = model.safety.journal
    let url = directory.appendingPathComponent("history.sqlite")
    let store = try HistoryStore(url: url)
    let root = Root(path: "/private/checkout")
    let yesterday = model.clock.addingTimeInterval(-86400)
    try store.record([
      Metric(scopeID: "home", kind: "volume", at: yesterday, value: 800, epoch: 0),
      Metric(scopeID: "home", kind: "volume", at: model.clock, value: 100, epoch: 0),
      Metric(
        scopeID: root.id, kind: "disk", at: yesterday, value: 30, epoch: 0, projectID: root.id),
    ])
    journal.queue.sync { journal.store = store }
    defer { journal.finish() }
    model.safety.volumes = [Capacity(id: "home", name: "Home", bytes: 500, home: true)]
    model.roots = [root]
    model.states[root.id] = ProjectState(total: 60, health: "Live")
    model.weekly.start(model)
    journal.queue.sync {}
    for _ in 0..<100 where model.weekly.week(project: root.id).change == nil {
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertEqual(model.weekly.week(project: nil).change, -300)
    XCTAssertEqual(model.weekly.week(project: root.id).change, 30)
    model.weekly.start(model)
    model.weekly.clear()
    journal.queue.sync {}
    await Task.yield()
    XCTAssertTrue(model.weekly.week(project: nil).days.isEmpty)
    XCTAssertTrue(model.weekly.week(project: root.id).days.isEmpty)
  }

  func testGitMarkersDoNotInferBranchesOrProcessOwners() {
    let rows = CheckoutEvidence.markers([
      ".github", ".git/config", ".git/worktrees/fix/gitdir", ".git/worktrees/fix/logs",
      "nested/.git/objects", "nested/node_modules", "worktrees/speculative",
    ])
    XCTAssertEqual(rows.map(\.id), ["", ".git/worktrees/fix", "nested"])
  }
}
