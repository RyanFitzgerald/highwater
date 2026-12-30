import XCTest

@testable import HighwaterCore

final class DetectionTests: XCTestCase {
  private func run(
    _ i: Int, seconds: Double = 100, outcome: RunOutcome = .succeeded,
    task: String = "build", workload: String = "4", partial: Bool = false,
    overlap: Int = 0
  ) -> MeasuredRun {
    let date = Date(timeIntervalSince1970: Double(i * 1000))
    return MeasuredRun(
      id: String(i), project: "p", task: task, workload: workload, outcome: outcome,
      start: date, end: date.addingTimeInterval(seconds), partial: partial, overlaps: overlap,
      peak: 100, cpu: 10, written: 0, growth: -8)
  }

  func testMedianExclusionsAndFixedBuild() throws {
    let history = [
      run(0, seconds: 900), run(1), run(2, seconds: 99), run(3, seconds: 101),
      run(4), run(5), run(6, outcome: .failed), run(7, outcome: .interrupted),
      run(8, partial: true), run(9, task: "test"), run(10, workload: "8"),
      run(11, outcome: .unknown),
    ]
    let slow = run(12, seconds: 140, overlap: 1)
    let comparison = RunComparison(slow, history: history.reversed())
    XCTAssertEqual(comparison.references.map(\.id), ["5", "4", "3", "2", "1"])
    XCTAssertEqual(comparison.exclusions.count, 7)
    XCTAssertEqual(comparison.regression?.percent, 40)
    XCTAssertTrue(comparison.contention)
    XCTAssertNil(comparison.differences.first { $0.metric == .writtenBytes }?.percent)
    XCTAssertFalse(RunComparison(slow, history: Array(history.prefix(4))).sufficient)
    let fixed = RunComparison(run(13), history: history + [slow], selected: "12")
    XCTAssertEqual(fixed.differences.first { $0.metric == .durationSeconds }?.change, -40)
    XCTAssertNil(fixed.regression)
    XCTAssertFalse(RunComparison(slow, history: history, selected: "6").sufficient)
    XCTAssertNil(
      RunComparison(
        slow,
        history: [
          run(1, seconds: 50), run(2, seconds: 60),
          run(3), run(4, seconds: 140), run(5, seconds: 180),
        ]
      ).regression)
  }

  func testBuildAndRestart() {
    var history = ListenerHistory()
    for index in 0..<6 {
      let key = ListenerHistory.Key(project: "p", image: "compiler", parent: "a", port: 0)
      XCTAssertEqual(history.observe(key, instance: String(index), age: 0, at: Double(index)), 0)
      let server = ListenerHistory.Key(project: "p", image: "node", parent: "a", port: 3000)
      for _ in 0..<2 {
        XCTAssertEqual(
          history.observe(server, instance: String(index), age: 0, at: Double(index)), index + 1)
      }
    }
    XCTAssertEqual(history.maximum(project: "p"), 6)
    XCTAssertEqual(history.maximum(project: "q"), 0)
    history.expire(at: 130, projects: ["p"])
    XCTAssertEqual(history.maximum(project: "p"), 0)
  }

  func testFileMovesAndGaps() {
    XCTAssertEqual(DetectionRules.fileBurst(netFiles: 0, allocated: 0, complete: true), false)
    XCTAssertNil(DetectionRules.fileBurst(netFiles: 2000, allocated: 0, complete: false))
    XCTAssertEqual(DetectionRules.fileBurst(netFiles: 1000, allocated: 0, complete: true), true)
    XCTAssertEqual(DetectionRules.fileBurst(netFiles: 0, allocated: 1 << 30, complete: true), true)
    XCTAssertEqual(DetectionRules.highCPUWhileAway(average: 220, secondsSinceInput: 320), true)
    XCTAssertNil(DetectionRules.highCPUWhileAway(average: nil, secondsSinceInput: 340))
    XCTAssertEqual(DetectionRules.highCPUWhileAway(average: 220, secondsSinceInput: 20), false)
  }

  func testCounterIdentityGapAndDeduplication() {
    var totals = RunCounters()
    let first = RunCounters.Sample(id: "a", cpu: nil, written: 100)
    let next = RunCounters.Sample(id: "a", cpu: 150, written: 110)
    totals.observe([first], at: 1, epoch: 1, complete: true)
    totals.observe([next, next], at: 3, epoch: 1, complete: true)
    XCTAssertEqual(totals.writtenBytes, 10)
    XCTAssertEqual(totals.cpuSeconds, 3)
    XCTAssertFalse(totals.partial)
    totals.observe([next], at: 4, epoch: 2, complete: true)
    XCTAssertTrue(totals.partial)
    XCTAssertEqual(totals.cpuSeconds, 3)
    totals.observe([.init(id: "b", cpu: 50, written: 200)], at: 5, epoch: 2, complete: true)
    XCTAssertEqual(totals.writtenBytes, 10)
  }
}
