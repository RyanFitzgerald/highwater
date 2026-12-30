import HighwaterCore
import RunKit
import SafetyKit
import SwiftUI
import XCTest

@testable import Highwater
@testable import ProcessKit

final class DetectionIntegrationTests: XCTestCase {
  func testStableModelAndRisingWorker() {
    XCTAssertFalse(MemoryRules.slow(Array(repeating: Int64(12 << 30), count: 11)))
    let lows = (0...10).map { Int64(1024 + $0 * 256) << 20 }
    XCTAssertTrue(MemoryRules.slow(lows))
    XCTAssertFalse(MemoryRules.slow(Array(lows.dropFirst())))
  }

  @MainActor func testPrivateComparisonAndCoverage() throws {
    let model = Monitor()
    let root = Root(path: "/private/build-location")
    model.roots = [root]
    model.sessions.archive = (0..<6).reversed().map { index in
      let start = Date(timeIntervalSince1970: Double(index * 1000))
      var record = SessionRecord(
        id: String(index), project: root.id, start: start,
        end: start.addingTimeInterval(index == 5 ? 150 : 100), peak: 100, disk: 0,
        count: 1, overlap: 0, partial: false, label: "private-worker")
      record.task = "private-task"
      record.workload = "private-settings"
      record.outcome = .succeeded
      record.cpuSeconds = 42
      record.writtenBytes = 0
      return record
    }
    let detection = DetectionModel(defaults: nil)
    detection.tick(model)
    let rows = detection.comparisons(session: "5")
    XCTAssertEqual(rows.first?["sampleCount"] as? Int, 5)
    XCTAssertEqual(rows.first?["sufficient"] as? Bool, true)
    let data = try JSONSerialization.data(withJSONObject: rows)
    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private"))
    model.sessions.archive[1].partial = true
    XCTAssertEqual(detection.comparisons(session: "5").first?["sufficient"] as? Bool, false)
    XCTAssertEqual(
      detection.comparisons(session: "5", baseline: "3").first?["sampleCount"] as? Int, 1)
    XCTAssertFalse(model.sessions.checkpoint(runID: "5", at: Date()))
    detection.reset()
    XCTAssertTrue(detection.comparisons().isEmpty)
  }

  @MainActor func testSnoozeAndProjectOverride() throws {
    let id = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
    defer { defaults.removePersistentDomain(forName: id) }
    let detection = DetectionModel(defaults: defaults)
    detection.preferences.disabled.insert(.restart)
    detection.preferences.overrides["one"] = [DetectionRule.restart.rawValue: true]
    let now = Date()
    XCTAssertTrue(detection.allowsNotification("Restart loop", project: "one", at: now))
    XCTAssertFalse(detection.allowsNotification("Restart loop", project: "two", at: now))
    detection.preferences.snooze = now.addingTimeInterval(60)
    XCTAssertFalse(detection.allowsNotification("Restart loop", project: "one", at: now))
    XCTAssertTrue(
      detection.allowsNotification("Restart loop", project: "one", at: now.addingTimeInterval(61)))
  }
}

extension DetectionIntegrationTests {
  @MainActor func testDuplicateReviewTracksOnlyMatchingInstances() async throws {
    let model = Monitor()
    model.active = true
    model.safety.notifications = false
    model.safety.monitor = model
    defer { model.shutdown() }
    let project = Root(path: "/Demo/studio-api")
    model.roots = [project]
    // Use the real grouping and exit rules with an isolated process census.
    // ProcessKit's passivePortsAndDeletedFile exercises the native collector.
    let session = UUID()
    let epoch = UInt64(Date().timeIntervalSince1970) - 1200
    let ports: [UInt16] = [8787, 50211, 50233, 65087]
    var engine = ProcessKit.Engine()
    var time = 0.0
    func sample(_ count: Int, complete: Bool = true) {
      time += 1
      let rows = (0...count).map { index -> ProcessKit.Reading in
        let pid = Int32(4000 + index)
        let id = ProcessInstanceID(
          sessionID: session, pid: pid,
          startSeconds: epoch + UInt64(index * 300), startMicroseconds: 10)
        let image = index == 0 ? "node" : "workerd"
        let identity = ProcessIdentity(
          id: id, parentPID: index == 0 ? 1 : 4000,
          name: image, executableID: image, realUID: 501, effectiveUID: 501,
          isSharedLauncher: false, directoryProjectID: project.id,
          directoryAvailable: true, directoryAmbiguous: false)
        return ProcessKit.Reading(
          identity: identity, bytes: Int64(110 + index * 20) << 20,
          cpu: Counter(user: time / 100, system: 0))
      }
      model.clock = Date()
      model.workers.snapshot = engine.update(
        Census(rows: rows, listed: Set(rows.map(\.id.pid)), complete: complete),
        scopes: [ProcessProject(id: project.id, path: project.path)], date: model.clock, now: time
      ) { identity in
        switch identity.id.pid {
        case 4000: Resources(ports: [50222])
        case 4001: Resources(ports: [8787, 50211])
        case 4002: Resources(ports: [50233, 65087])
        default: Resources(ports: [9000])
        }
      }
      model.detection.tick(model)
    }
    sample(2)
    let item = try XCTUnwrap(model.safety.active.first { $0.family == "Duplicate service" })
    let review = try XCTUnwrap(ServiceReview(item, model: model))
    XCTAssertEqual(review.groups.count, 1)
    XCTAssertEqual(ServiceReview.sharedParent(review.groups[0]), 4000)
    XCTAssertEqual(model.detection.anomalies().first?["sharedParent"] as? Bool, true)
    XCTAssertEqual(Set(review.groups[0].map { $0.id.pid }), [4001, 4002])
    XCTAssertEqual(review.groups[0].flatMap(\.listeningPorts).sorted(), ports)
    XCTAssertNil(ServiceReview(item, model: model, now: review.observedAt.addingTimeInterval(22)))
    XCTAssertEqual(model.detection.anomalies().first?["observedListeningPorts"] as? [UInt16], ports)
    XCTAssertFalse(
      String(
        decoding: try JSONSerialization.data(withJSONObject: model.detection.anomalies()),
        as: UTF8.self
      ).contains("workerd"))
    model.page = .incidents
    model.safety.selected = item.id
    for dark in [true, false] {
      try ScreenTests().draw(
        Inspector(model: model).frame(width: dark ? 1096 : 850, height: 750),
        name: dark ? "ServiceReview" : "ServiceReviewSmall", dark: dark)
    }
    model.detection.markExpected(item, review: review, in: model)
    let closed = try XCTUnwrap(model.safety.records.first { $0.id == item.id })
    XCTAssertTrue(closed.markedExpected)
    XCTAssertNil(ServiceReview(closed, model: model))
    model.agentAccess.configure(.read, save: false)
    let reply = model.agentAccess.answer(
      AgentRequest(tool: .incidents), current: nil, model: model, preview: true)
    let rows = try XCTUnwrap(reply.structuredContent["rows"] as? [[String: Any]])
    XCTAssertEqual(rows.first?["markedExpected"] as? Bool, true)
    XCTAssertEqual(rows.first?["observedListeningPorts"] as? [UInt16], ports)
    XCTAssertFalse(reply.text.contains("workerd"))
    XCTAssertTrue(model.flight.history.contains { $0.markedExpected == true && $0.kind == .alert })
    sample(2)
    XCTAssertTrue(model.safety.active.isEmpty)
    model.detection.undoExpected(closed, in: model)
    let reopened = try XCTUnwrap(model.safety.active.first)
    XCTAssertNotEqual(reopened.id, closed.id)
    model.detection.markExpected(reopened, review: review, in: model)
    XCTAssertTrue(model.safety.active.isEmpty)
    sample(3, complete: false)
    XCTAssertTrue(model.safety.active.isEmpty)
    sample(3)
    let expanded = try XCTUnwrap(model.safety.active.first)
    XCTAssertEqual(expanded.measured, 3)
    model.detection.markExpected(expanded, review: review, in: model)
    XCTAssertEqual(model.safety.active.first?.id, expanded.id)
    XCTAssertEqual(model.workers.live.count, 4)
    model.safety.restoreIncidents([expanded, item])
    XCTAssertEqual(model.safety.records.count, 1)
    XCTAssertTrue(model.safety.records[0].stale)
    XCTAssertNil(ServiceReview(expanded, model: model))
    // The collector requires two complete samples before confirming an exit.
    sample(1)
    XCTAssertTrue(model.safety.active.first?.stale == true)
    sample(1)
    XCTAssertTrue(model.safety.active.isEmpty)
    XCTAssertTrue(model.workers.live.contains { $0.id.pid == 4001 })
    let resolved = try XCTUnwrap(model.safety.records.first)
    XCTAssertFalse(resolved.markedExpected)
    XCTAssertNil(ServiceReview(resolved, model: model))
    XCTAssertTrue(resolved.serviceSummary.contains(String(ports[0])))
  }
}
