import RunKit
import SafetyKit
import XCTest

@testable import Highwater

final class CoordinationTests: XCTestCase {
  private func reserve(_ workers: Int, memory: Int64? = nil, renewal: String? = nil) -> AgentRequest
  {
    AgentRequest(
      tool: .reserve, workers: workers, memoryBytes: memory,
      requestID: UUID().uuidString, reservationID: renewal)
  }

  func testCoordinatedSlotsAndRenewalUnderLoad() throws {
    var plan = ResourcePlan()
    plan.limit = 7
    var load = ResourcePlan.Load(freeMemory: 900, freeDisk: 1000, liveMemory: ["run": 10])
    let first = try XCTUnwrap(
      plan.reserve(reserve(5, memory: 600), owner: "a", run: "run", at: 1, load: load))
    let work = AgentRequest(tool: .preflight, workers: 4, memoryBytes: 250)
    XCTAssertEqual(plan.advise(work, load: load).count, 2)
    XCTAssertNil(plan.reserve(reserve(4), owner: "b", run: nil, at: 2, load: load))
    load.liveMemory["run"] = 510
    load.freeMemory = 400
    XCTAssertEqual(plan.advise(work, load: load).count, 2)
    XCTAssertNotNil(plan.reserve(reserve(2), owner: "b", run: nil, at: 3, load: load))
    XCTAssertEqual(plan.advise(work, load: load).count, 0)
    XCTAssertFalse(plan.release(first.id, owner: "b"))
    load.busy = true
    load.freeMemory = 1
    let renewal = reserve(5, renewal: first.id)
    XCTAssertNil(plan.reserve(renewal, owner: "b", run: "run", at: 4, load: load))
    let next = try XCTUnwrap(plan.reserve(renewal, owner: "a", run: "run", at: 5, load: load))
    XCTAssertEqual(next.memory, 600)
    XCTAssertEqual(next.expires, first.expires + 4)
    XCTAssertNil(
      plan.reserve(reserve(6, renewal: first.id), owner: "a", run: "run", at: 5, load: load))
    plan.prune(at: next.expires) { _ in true }
    XCTAssertEqual(plan.used, 0)
    XCTAssertNil(plan.reserve(renewal, owner: "a", run: "run", at: next.expires, load: load))
  }

  func testMissingAndOldMeasurements() {
    var plan = ResourcePlan()
    plan.limit = 7
    let request = AgentRequest(tool: .preflight, workers: 4)
    var load = ResourcePlan.Load(freeMemory: 100, freeDisk: 100)
    load.pressureKnown = false
    XCTAssertEqual(plan.advise(request, load: load).count, 1)
    load.critical = true
    XCTAssertEqual(plan.advise(request, load: load).count, 0)
    load.stale = true
    XCTAssertEqual(plan.advise(request, load: load).status, "unknown")
    load.stale = false
    load.freeMemory = nil
    XCTAssertEqual(plan.advise(request, load: load).status, "unknown")
  }

  @MainActor func testReservationReceiptsAndRevocation() async throws {
    let model = Monitor()
    let access = model.agentAccess
    access.configure(.review, save: false)
    access.plan.limit = 7
    let load = ResourcePlan.Load(freeMemory: 100, freeDisk: 100)
    for outcome in ["expired", "released", "revoked"] {
      let id = UUID()
      let request = reserve(1)
      XCTAssertTrue(access.startReceipt(.init(id: id, request: request)))
      let claim = try XCTUnwrap(
        access.plan.reserve(
          request, owner: "a", run: nil,
          at: ProcessInfo.processInfo.systemUptime - (outcome == "expired" ? 121 : 0), load: load))
      access.receipts[id]?.reservationID = claim.id
      access.receipts[id]?.expires = claim.expires
      access.complete(id, "reserved")
      XCTAssertNotNil(access.receipts[id]?.object["expiresInSeconds"])
      switch outcome {
      case "expired": access.prune(model)
      case "released": XCTAssertTrue(access.release(claim.id, owner: "a"))
      default: access.revoke("a")
      }
      XCTAssertEqual(access.receipts[id]?.status, outcome)
      XCTAssertEqual(access.plan.used, 0)
    }
    access.grants["a"] = .init(id: "a", run: "r", reservations: true)
    XCTAssertFalse(access.allowed(reserve(2), model: model, workerRun: nil))
    access.configure(.off, save: false)
    XCTAssertTrue(access.grants.isEmpty)
  }

  func testListenerTransitionsAndPausedFeed() throws {
    var feed = AgentEvents()
    let now = Date()
    feed.observePorts([3000], at: now)
    feed.update([], slots: 3, at: now)
    let cursor = try XCTUnwrap(feed.read(nil, limit: 12)["nextCursor"] as? String)
    feed.observePorts([3001], at: now.addingTimeInterval(5))
    feed.update([], slots: 3, at: now.addingTimeInterval(5))
    let rows = try XCTUnwrap(feed.read(cursor, limit: 12)["rows"] as? [[String: Any]])
    XCTAssertEqual(rows.first?["newlyObserved"] as? [UInt16], [3001])
    XCTAssertEqual(rows.first?["noLongerObserved"] as? [UInt16], [3000])
    feed.update([], slots: 3, at: now.addingTimeInterval(120))
    XCTAssertEqual(feed.read(cursor, limit: 1)["gap"] as? Bool, true)
  }

  func testExpiredCursorAndChangedEvent() throws {
    var feed = AgentEvents()
    let now = Date()
    var event = HistoryEvent(.alert, at: now)
    feed.update([event], slots: 7, at: now)
    let first = try XCTUnwrap(feed.read(nil, limit: 12)["nextCursor"] as? String)
    feed.update([event], slots: 7, at: now)
    XCTAssertEqual((feed.read(first, limit: 12)["rows"] as? [Any])?.count, 0)
    event.memoryBytes = 800
    feed.update([event], slots: 7, at: now)
    XCTAssertEqual((feed.read(first, limit: 12)["rows"] as? [Any])?.count, 1)
    for i in 0...300 { feed.update([], slots: i % 2, at: now) }
    XCTAssertEqual(feed.read(first, limit: 1)["gap"] as? Bool, true)
  }

  @MainActor func testTrafficConsentAndPaging() async throws {
    let model = Monitor()
    model.active = true
    model.safety.notifications = false
    model.safety.monitor = model
    let access = model.agentAccess
    access.configure(.read, save: false)
    model.safety.accept(
      Signal(.trigger, severity: .warning, measured: 54_321_098),
      DetectionRule.upload.rawValue, "test")
    func call(_ tool: AgentRequest.Tool) -> AgentReply {
      access.answer(AgentRequest(tool: tool), current: nil, model: model)
    }
    XCTAssertTrue(call(.network).isError)
    XCTAssertTrue(call(.reclaim).text.contains("notRun"))
    access.shareTraffic = true
    XCTAssertTrue(call(.incidents).text.contains("54321098"))
    XCTAssertTrue(call(.events).text.contains("upload"))
    access.shareTraffic = false
    XCTAssertFalse(call(.incidents).text.contains("54321098"))
    XCTAssertFalse(call(.events).text.contains("upload"))
    XCTAssertFalse(call(.timeline).text.contains("upload"))
    var events = [HistoryEvent]()
    for i in 0...15 {
      var event = HistoryEvent(.reading, at: Date().addingTimeInterval(Double(i)))
      event.contributors = (0..<5).map { _ in
        Contributor(
          id: UUID(), project: UUID(), assignment: .registered, bytes: 1234, change: 1,
          cpuPercent: 5, since: Date())
      }
      events.append(event)
    }
    model.flight.append(events, journal: model.safety.journal)
    let page = call(.timeline)
    XCTAssertFalse(page.isError)
    XCTAssertTrue(page.text.contains("nextOffset"))
    XCTAssertLessThanOrEqual(page.text.utf8.count, 12000)
    XCTAssertEqual(call(.requestStatus).isError, true)
    model.shutdown()
  }

  @MainActor func testHistoryClearPreservesRulesAndObsoleteComparisonResolves() async {
    let detection = DetectionModel(defaults: nil)
    detection.preferences.disabled.insert(.memory)
    detection.preferences.overrides["test"] = [DetectionRule.memory.rawValue: true]
    detection.reset()
    XCTAssertFalse(detection.preferences.enabled(.memory, project: nil))
    XCTAssertTrue(detection.preferences.enabled(.memory, project: "test"))
    let model = Monitor()
    model.safety.notifications = false
    model.safety.accept(
      Signal(.trigger, severity: .warning), DetectionRule.regression.rawValue,
      "test", project: "test")
    XCTAssertEqual(model.safety.active.count, 1)
    detection.retireRegression("test", model: model)
    XCTAssertTrue(model.safety.active.isEmpty)
    detection.reset(resetPreferences: true)
    XCTAssertTrue(detection.preferences.enabled(.memory, project: nil))
  }
}
