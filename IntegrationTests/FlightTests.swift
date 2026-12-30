import ProcessKit
import SafetyKit
import XCTest

@testable import Highwater

final class FlightTests: XCTestCase {
  @MainActor func testBatchedDetailFlushesWithIncidentAndRespectsRemoval() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try HistoryStore(url: folder.appendingPathComponent("history.sqlite"))
    let journal = Journal()
    journal.queue.sync { journal.store = store }
    defer { journal.finish() }
    let recorder = FlightRecorder()
    let now = Date()
    let project = UUID()
    let worker = HistoryEvent(.processObserved, at: now, project: project)
    let exit = HistoryEvent(.exitObserved, at: now.addingTimeInterval(5))
    recorder.append([worker, exit], journal: journal)
    journal.queue.sync {}
    XCTAssertEqual(recorder.history.count, 2)
    XCTAssertTrue(try store.events().isEmpty)
    recorder.purge(project.uuidString)
    let alert = HistoryEvent(.alert, at: now.addingTimeInterval(10))
    recorder.append([alert], journal: journal)
    journal.queue.sync {}
    XCTAssertEqual(try store.events().map(\.id), [alert.id, exit.id])
    recorder.append([worker], journal: journal)
    recorder.clear()
    recorder.flush(journal)
    journal.queue.sync {}
    XCTAssertEqual(try store.events().count, 2)
    recorder.append([worker], journal: journal)
    recorder.flush(journal)
    journal.queue.sync {}
    XCTAssertEqual(try store.events().count, 3)
  }

  @MainActor func testReplayCannotExposePrivateScopeOrAuthorizeProcess() async throws {
    let model = Monitor()
    let project = Root(path: "/Users/private-name/SecretWorkspace")
    model.roots = [project]
    let now = model.clock
    let secret = "/Users/private-name/tool --prompt SecretPrompt"
    var engine = AlertEngine()
    let opened = try XCTUnwrap(
      engine.evaluate(
        Signal(.trigger, severity: .critical), family: "pressure", scopeID: secret, at: now,
        uptime: 0
      ).incident)
    model.flight.observe(opened, journal: model.safety.journal)
    let recovered = try XCTUnwrap(
      engine.evaluate(
        Signal(.recover), family: "pressure", scopeID: secret, at: now.addingTimeInterval(240),
        uptime: 240
      ).incident)
    model.flight.observe(recovered, journal: model.safety.journal)
    let output = model.flight.events()
    XCTAssertEqual(output.count, 2)
    XCTAssertEqual(output.first?["kind"] as? String, "recovery")
    XCTAssertEqual(output.last?["durationSeconds"] as? Double, 240)
    let encoded = String(
      decoding: try JSONSerialization.data(withJSONObject: output), as: UTF8.self)
    XCTAssertFalse(encoded.contains("private-name"))
    XCTAssertFalse(encoded.contains("Secret"))
    XCTAssertFalse(encoded.contains("pid"))
    XCTAssertNil(model.workers.inspected)
    model.clearHistory()
    XCTAssertTrue(model.flight.events().isEmpty)
  }

  @MainActor func testProjectRemovalRedactsGlobalHistoryAndRollingBuffer() async throws {
    let model = Monitor()
    let project = Root(path: "/private/fixture")
    model.roots = [project]
    model.safety.monitor = model
    let owner = try XCTUnwrap(UUID(uuidString: project.id))
    var event = HistoryEvent(.summary, at: model.clock)
    event.contributors = [
      Contributor(
        id: UUID(), project: owner, assignment: .directory,
        bytes: 4 << 30, change: 2 << 30, cpuPercent: 60, since: model.clock)
    ]
    model.flight.append(
      [event, HistoryEvent(.runStarted, at: model.clock, project: owner)],
      journal: model.safety.journal)
    model.safety.purge(project.id)
    let remaining = model.flight.events()
    XCTAssertEqual(remaining.count, 1)
    XCTAssertNil(remaining[0]["contributors"])
    XCTAssertEqual(remaining[0]["coverage"] as? String, "partial")
  }

  @MainActor func testGapAndMarkRemainDistinct() async {
    let model = Monitor()
    model.flight.interrupt(sleep: true)
    model.clock = Date().addingTimeInterval(120)
    model.flight.interrupt(sleep: false)
    model.flight.tick(model)
    model.safety.checkpoint(model)
    let events = model.flight.events()
    XCTAssertTrue(events.contains { $0["kind"] as? String == "sleep" })
    XCTAssertTrue(events.contains { $0["kind"] as? String == "mark" })
    XCTAssertEqual(model.flight.events(limit: 1).count, 1)
  }
}

extension FlightTests {
  @MainActor func testConfirmedExitAfterTwoMissingSamplesAndBusyCensus() async throws {
    let recorder = FlightRecorder()
    let start = Date()
    let session = UUID()
    let root = UUID()
    func worker(_ pid: Int32, project: UUID? = nil) -> FlightProcess {
      FlightProcess(
        id: ProcessInstanceID(sessionID: session, pid: pid, startSeconds: 1, startMicroseconds: 1),
        executableID: "image", projectID: project?.uuidString, runID: nil, evidence: .directory,
        footprintBytes: 1024, cpuPercent: nil, agent: false)
    }
    let target = worker(10, project: root)
    func sample(
      _ rows: [FlightProcess], _ seconds: Double, complete: Bool = true,
      exits: [ProcessInstanceID] = []
    ) -> [HistoryEvent] {
      recorder.sampleProcesses(
        rows, exits: exits, at: start.addingTimeInterval(seconds), uptime: seconds,
        epoch: 0, complete: complete)
    }
    XCTAssertTrue(sample([], 0).isEmpty)
    let observed = sample([target, worker(11)], 10)
    XCTAssertEqual(observed.count, 1)
    let token = try XCTUnwrap(observed.first?.subject)
    XCTAssertTrue(sample([], 20).isEmpty)
    let exits = sample([], 30, exits: [target.id])
    XCTAssertEqual(exits.first?.subject, token)
    XCTAssertEqual(exits.first?.kind, .exitObserved)
    let burst = sample((100...150).map { worker(Int32($0), project: root) }, 40)
    XCTAssertEqual(burst.count, 32)
    XCTAssertTrue(recorder.processDetailLimited)
    XCTAssertFalse(burst.contains { $0.isGap })
    let gap = try XCTUnwrap(sample([], 50, complete: false).first)
    XCTAssertTrue(gap.isGap)
    XCTAssertTrue(sample([], 60, complete: false).isEmpty)
    let resumed = try XCTUnwrap(sample([], 70).first)
    XCTAssertEqual(resumed.id, gap.id)
    XCTAssertEqual(resumed.duration, 30)
  }

  @MainActor func testIdleReturnNeverForcesSheetAndOffSuppressesBanner() async {
    let recorder = FlightRecorder()
    let now = Date()
    recorder.observeAbsence(at: now, idle: 0, minutes: 60)
    recorder.observeAbsence(at: now.addingTimeInterval(4000), idle: 1, minutes: 60)
    XCTAssertFalse(recorder.hasReturnSummary)
    recorder.observeAbsence(at: now.addingTimeInterval(8000), idle: 3800, minutes: 60)
    recorder.observeAbsence(at: now.addingTimeInterval(8010), idle: 1, minutes: 60)
    XCTAssertTrue(recorder.hasReturnSummary)
    XCTAssertFalse(recorder.showAway)
    recorder.observeAbsence(at: now.addingTimeInterval(8020), idle: 1, minutes: 0)
    XCTAssertFalse(recorder.hasReturnSummary)
  }

  func testSelectionKeepsSameTickRowAndUsesNewIncidentPeak() {
    let now = Date()
    let worker = HistoryEvent(.processObserved, at: now)
    let mark = HistoryEvent(.mark, at: now)
    var selection = FlightSelection(cursor: now, selected: mark.id)
    selection.selectNearest(in: [worker, mark])
    XCTAssertEqual(selection.selected, mark.id)
    XCTAssertFalse(FlightFilter.highlights.includes(worker))
    XCTAssertTrue(FlightFilter.all.includes(worker))
    var alert = HistoryEvent(.alert, at: now)
    alert.peakAt = now.addingTimeInterval(30)
    selection.inspect(alert)
    XCTAssertEqual(selection.cursor, alert.peakAt)
    selection.inspect(nil)
    XCTAssertNil(selection.cursor)
  }

  @MainActor func testCapKeepsOpenIncident() async throws {
    let model = Monitor()
    var open = HistoryEvent(.alert, at: model.clock)
    open.memoryBytes = 12 << 30
    model.flight.append([open], journal: model.safety.journal)
    let rows = (1...5010).map {
      HistoryEvent(.mark, at: model.clock.addingTimeInterval(Double($0)))
    }
    model.flight.append(rows, journal: model.safety.journal)
    XCTAssertTrue(model.flight.history.contains(open))
    XCTAssertLessThanOrEqual(model.flight.history.count, 5001)
  }
}
