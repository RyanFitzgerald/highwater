import ProcessKit
import XCTest
@testable import Highwater

final class PowerTests: XCTestCase {
  @MainActor func testContinuityAndObservedCost() throws {
    let power = PowerModel()
    let session = UUID()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func record(_ t: Double, _ cpu: Double, _ writes: UInt64, started: UInt64 = 1, complete: Bool = true) {
      let id = ProcessInstanceID(sessionID: session, pid: 20, startSeconds: started, startMicroseconds: 0)
      let member = AppMember(id: id, name: "Local app", agent: nil, terminal: nil, project: nil,
                             bytes: 1_000_000, cpu: cpu, host: "Local app", viaTerminal: false)
      power.record([AppUsage(id: "private", name: "Local app", pid: 20, members: [member])],
                   date: start.addingTimeInterval(t), uptime: t, censusComplete: complete, generation: 0,
                   foregroundID: "other", writes: [id: writes])
    }
    record(0, 99, 50)
    record(5, 100, 100)
    record(15, 40, 200)
    let row = try XCTUnwrap(power.activity["private"])
    XCTAssertEqual(row.average, 60)
    XCTAssertEqual(row.peak, 100)
    XCTAssertEqual(row.cpuTime, 9)
    XCTAssertEqual(row.background, 15)
    XCTAssertEqual(row.writesPerSecond, 10)
    XCTAssertEqual(row.points.last?.appAndHelperCPU, 40)
    record(25, 900, 800, started: 2)
    XCTAssertNil(power.activity["private"]?.writesPerSecond)
    XCTAssertEqual(power.activity["private"]?.cpuTime, 9)
    power.interrupt(sleep: true, at: start.addingTimeInterval(26))
    power.interrupt(sleep: false, at: start.addingTimeInterval(36))
    record(37, 850, 1_000, started: 2)
    XCTAssertEqual(power.events.map(\.label), ["Sleep", "Wake"])
    XCTAssertEqual(power.activity["private"]?.measured, 15)
    XCTAssertFalse(String(describing: power.summary()).contains("private"))
    record(4000, 800, 4_000)
    XCTAssertEqual(power.activity["private"]?.measured, 0)
    record(4010, 20, 4_100, complete: false)
    XCTAssertNil(power.activity["private"]?.points.last?.appAndHelperCPU)
    record(4020, 30, 4_200)
    XCTAssertNil(power.activity["private"]?.points.last?.appAndHelperCPU)
    record(4030, 40, 4_300)
    XCTAssertEqual(power.activity["private"]?.points.last?.appAndHelperCPU, 40)
    power.clear()
    XCTAssertTrue(power.activity.isEmpty)
    XCTAssertTrue(power.events.isEmpty)
  }

  @MainActor func testPowerSummaryContainsNoAppOrProcessIdentifiers() async throws {
    let model = Monitor()
    model.active = true
    model.platform.start()
    defer { model.platform.stop() }
    for _ in 0..<100 where model.platform.snapshot.sampledAt == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    model.clock = Date()
    model.power.tick(model)
    model.power.tick(model)
    let summary = model.power.summary()
    XCTAssertEqual(model.power.history.count, 1)
    XCTAssertTrue(JSONSerialization.isValidJSONObject(summary))
    XCTAssertEqual(summary["available"] as? Bool, true)
    XCTAssertNil(summary["apps"])
    XCTAssertNil(summary["pid"])
    XCTAssertNil(summary["path"])
    XCTAssertEqual(summary["graphicsChecked"] as? Bool, false)
    XCTAssertNil(summary["metalDeviceCount"])
    XCTAssertEqual(summary["sleepAssertionsAvailable"] as? Bool,
                   model.platform.snapshot.sleepAssertions != nil)
    model.power.checkIdle()
    await model.power.checkGraphics()
    let graphics = try XCTUnwrap(model.power.graphics)
    let details = model.power.summary()
    XCTAssertTrue(JSONSerialization.isValidJSONObject(details))
    XCTAssertEqual(details["metalDeviceCount"] as? Int, graphics.devices.count)
    XCTAssertEqual(details["inputIdleSampleAvailable"] as? Bool, model.power.inputIdleSeconds != nil)
    XCTAssertNil(details["inputIdleSeconds"])
    for device in graphics.devices {
      XCTAssertFalse(String(describing: details).contains(device.name))
    }
    model.power.clear()
    model.power.tick(model)
    XCTAssertTrue(model.power.history.isEmpty)
    XCTAssertNil(model.power.graphics)
    XCTAssertNil(model.power.inputIdleSeconds)
  }
}

extension PowerTests {
  @MainActor func testVersionComparisonRequiresCompleteAdjacentMeasurements() throws {
    var row = PowerActivity(id: "local", name: "Local app")
    func sample(_ epoch: Int, _ seconds: Double, _ cpu: Double?) {
      row.points.append(PowerInterval(date: Date(), seconds: seconds, cpu: 900, memory: nil,
        helpers: nil, background: nil, epoch: epoch, appAndHelperCPU: cpu))
    }
    row.versions = [1: "1.0", 2: "2.0"]
    sample(1, 20, 90)
    sample(1, 40, 0)
    sample(2, 30, 40)
    sample(2, 30, nil)
    XCTAssertNil(row.versionComparison)
    sample(2, 30, 60)
    let comparison = try XCTUnwrap(row.versionComparison)
    XCTAssertTrue(comparison.contains("v1.0 " + appCPU(30)))
    XCTAssertTrue(comparison.contains("v2.0 " + appCPU(50)))
    XCTAssertFalse(comparison.contains(appCPU(900)))
    row.versions[2] = "1.0"
    XCTAssertNil(row.versionComparison)
    row.versions[2] = nil
    sample(3, 30, 10)
    sample(3, 30, 10)
    row.versions[3] = "3.0"
    XCTAssertNil(row.versionComparison)
    row.versions[2] = "3.0"
    XCTAssertNotNil(row.versionComparison)
  }
}
