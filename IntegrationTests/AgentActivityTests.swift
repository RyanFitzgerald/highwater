import Foundation
import ProcessKit
import SafetyKit
import XCTest

@testable import Highwater

final class AgentActivityTests: XCTestCase {
  let session = UUID()
  func id(_ pid: Int32, _ start: UInt64 = 1) -> ProcessInstanceID {
    ProcessInstanceID(sessionID: session, pid: pid, startSeconds: start, startMicroseconds: 0)
  }
  func agent(
    _ root: ProcessInstanceID, _ bytes: Int64?, child: ProcessInstanceID? = nil,
    project: String? = "one", image: String? = "a"
  ) -> AgentSessionUsage {
    let members = ([root] + [child].compactMap { $0 }).map { pid in
      AppMember(
        id: pid, name: pid == root ? "codex" : "node", agent: "Codex", terminal: nil,
        project: project, bytes: pid == root ? bytes : 100, cpu: 2, host: "Orca",
        viaTerminal: false,
        agentRoot: root)
    }
    return AgentSessionUsage(
      id: root, name: "Codex", host: "Orca", members: members, runID: nil, executableID: image)
  }
  func feed(
    _ activity: inout AgentActivity, _ rows: [AgentSessionUsage], _ time: Double,
    _ writes: [Int32: UInt64], epoch: UInt64 = 1
  ) {
    var counters = [ProcessInstanceID: AgentCounter]()
    for row in rows {
      for member in row.members {
        counters[member.id] = AgentCounter(image: row.executableID, written: writes[member.id.pid])
      }
    }
    activity.update(
      rows, counters: counters, at: Date(timeIntervalSince1970: time),
      uptime: time, epoch: epoch, complete: true)
  }
  func testRatesAndGrowthExcludeReassignedAndReusedWorkers() throws {
    var a = AgentActivity()
    feed(
      &a, [agent(id(10), 50, child: id(11)), agent(id(20), 200)], 100, [10: 10, 11: 100, 20: 0])
    XCTAssertNil(a.live.first?.writeRate)
    feed(
      &a, [agent(id(10), 60, child: id(11)), agent(id(20), 160)], 105, [10: 110, 11: 125, 20: 0])
    XCTAssertEqual(a.live.map(\.change), [10, -40])
    XCTAssertEqual(a.live.map(\.writeRate), [25, 0])
    XCTAssertEqual(a.live.first?.rates[id(11)], 5)
    XCTAssertEqual(a.live.first?.cpuHundredths.map(\.bytes), [400, 400])
    XCTAssertEqual(a.live.first?.writes.map(\.bytes), [25])
    feed(
      &a, [agent(id(10), 60), agent(id(20), 160, child: id(11))], 110, [10: 0, 11: 99999, 20: 10])
    XCTAssertNil(a.live.first?.writeRate)
    XCTAssertTrue(a.live[1].partial)
    XCTAssertNil(a.live[1].change)
    XCTAssertEqual(a.live[1].writeRate, 2)
    XCTAssertTrue(a.live[1].writes.isEmpty)
    feed(
      &a, [agent(id(10, 111), 999), agent(id(20), 999, image: "b")], 115, [10: 30000, 20: 30000])
    XCTAssertTrue(a.live.allSatisfy { $0.change == nil && $0.writeRate == nil })
  }
  func testGapsMissingMeasurementsAndHistoryLimit() {
    var a = AgentActivity()
    for i in 1...100 {
      feed(&a, [agent(id(1), Int64(i))], Double(i * 5), [1: UInt64(i)])
    }
    XCTAssertEqual(a.live.first?.change, 60)
    feed(&a, [agent(id(1), nil)], 505, [:])
    XCTAssertNil(a.live.first?.change)
    feed(&a, [agent(id(1), 999)], 510, [1: 300])
    XCTAssertNil(a.live.first?.writeRate)
    XCTAssertNil(a.live.first?.change)
    feed(&a, [agent(id(1), 1000)], 540, [1: 600])
    XCTAssertNil(a.live.first?.change)
    XCTAssertNil(a.live.first?.writeRate)
    feed(&a, [agent(id(1), 2000)], 545, [1: 800], epoch: 2)
    XCTAssertNil(a.live.first?.change)
    XCTAssertNil(a.live.first?.writeRate)
  }
  func testIncidentKeepsFirstScopedObservationAndExactProcessLink() throws {
    var a = AgentActivity()
    var engine = AlertEngine()
    let now = Date(timeIntervalSince1970: 105)
    func incident(_ family: String, _ scope: String) throws -> Incident {
      try XCTUnwrap(
        engine.evaluate(
          Signal(.trigger, severity: .warning), family: family, scopeID: scope,
          at: now, uptime: 105, projectID: "one"
        ).incident)
    }
    let leak = try incident("Memory trend", id(11).key)
    let memory = try incident("Memory budget", "one")
    let disk = try incident("growth", "one")
    let other = try incident("Memory trend", id(11, 2).key)
    let list = [
      agent(id(10), 50, child: id(11)), agent(id(20), 200), agent(id(30), 9999, project: "two"),
    ]
    feed(&a, list, 100, [10: 0, 11: 0, 20: 0, 30: 0])
    feed(&a, list, 105, [10: 0, 11: 500, 20: 100, 30: 9999])
    a.capture(engine.active, at: now)
    XCTAssertEqual(a.evidence[leak.id]?.id.instance, id(10))
    XCTAssertEqual(a.evidence[memory.id]?.id.instance, id(20))
    XCTAssertEqual(a.evidence[disk.id]?.id.instance, id(10))
    XCTAssertNil(a.evidence[other.id])
    a.gap()
    feed(&a, [agent(id(10, 106), 999)], 110, [10: 99999])
    a.capture(engine.active, at: now.addingTimeInterval(5))
    XCTAssertEqual(a.evidence[memory.id]?.id.instance, id(20))
    XCTAssertFalse(a.live.contains { $0.id == a.evidence[leak.id]?.id })
    var late = AgentActivity()
    feed(&late, list, 500, [:])
    late.capture(engine.active, at: now.addingTimeInterval(395))
    XCTAssertTrue(late.evidence.isEmpty)
  }
}
