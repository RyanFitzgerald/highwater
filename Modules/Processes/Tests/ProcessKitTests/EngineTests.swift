import Foundation
import Testing
@testable import ProcessKit

private let session = UUID()
private let a = ProcessProject(id: "a", path: "/src/a", memoryBudgetBytes: 100)
private let b = ProcessProject(id: "b", path: "/src/ab")
private let nested = ProcessProject(id: "nested", path: "/src/a/nested")

private func row(_ pid: Int32, parent: Int32 = 1, start: UInt64 = 5, cwd: String? = "a",
                 image: String = "node", bytes: Int64? = 10, cpu: Double = 0) -> Reading {
    let id = ProcessInstanceID(sessionID: session, pid: pid, startSeconds: start, startMicroseconds: 10)
    let identity = ProcessIdentity(id: id, parentPID: parent, name: image, executableID: image + "-image",
                                   realUID: 501, effectiveUID: 501, isSharedLauncher: Ownership.shared(image),
                                   directoryProjectID: cwd, directoryAvailable: true, directoryAmbiguous: false)
    return Reading(identity: identity, bytes: bytes, cpu: Counter(user: cpu, system: 0))
}

private extension Engine {
    mutating func tick(_ time: Int, _ rows: [Reading], complete: Bool = true,
                       registrations: [ProcessRegistration] = [], cpuAlerts: Bool = false,
                       unreadable: Set<Int32> = []) -> ProcessSnapshot {
        update(Census(rows: rows, listed: Set(rows.map { $0.id.pid }).union(unreadable),
                      complete: complete, unknown: unreadable),
               scopes: [a,b], registrations: registrations, date: Date(timeIntervalSince1970: Double(100 + time)),
               now: Double(time), cpuAlerts: cpuAlerts)
    }
}

@Test func siblingsAndSharedLaunchers() {
    let matcher = DirectoryMatcher([a, b, nested])
    #expect(matcher.match("/src/a/nested/src").project == "nested")
    #expect(matcher.match("/src/a").project == "a")
    #expect(matcher.match("/src/ab/src").project == "b")
    #expect(matcher.match("/src/abc").project == nil)
    var engine = Engine()
    let rows = [row(2), row(3, cwd: "b"), row(4, parent: 2, image: "Code Helper"),
                row(5, parent: 4, cwd: nil), row(6, parent: 2, cwd: nil, bytes: 300),
                row(7, parent: 2, start: 1, cwd: nil), row(8, parent: 2, image: "zsh"),
                row(9, parent: 8, cwd: "b")]
    let tick = engine.tick(0, rows)
    #expect(tick.processes.map(\.evidence) ==
        [.directory, .directory, .shared, .unassigned, .likely, .unassigned, .shared, .directory])
    let next = engine.tick(10, rows.reversed())
    #expect(next.projects[0].footprintBytes == 310)
    #expect(next.projects[0].likelyBytes == 300)
    #expect(next.projects[0].budgetEligibleBytes == 10)
    #expect(!next.projects[0].budgetExceeded)
    #expect(next.projects[1].footprintBytes == 20)
}

@Test func explicitRunsAndReparenting() {
    var engine = Engine()
    let shell = row(2, image: "zsh")
    let child = row(3, parent: 2)
    let inner = row(4, parent: 3, cwd: "b")
    let worker = row(5, parent: 4, cwd: "b")
    let conflict = row(6, parent: 2, cwd: "b")
    let registrations = [ProcessRegistration(id: shell.id, projectID: "a", runID: "outer"),
                         ProcessRegistration(id: inner.id, projectID: "b", runID: "inner")]
    let first = engine.tick(0, [worker, conflict, shell, child, inner], registrations: registrations)
    #expect(first.processes.map(\.evidence) == [.descendant, .ambiguous, .registered, .descendant, .registered])
    #expect(first.processes[0].runID == "inner")
    #expect(first.processes[1].projectID == nil)
    #expect(first.processes[1].runID == "outer")
    #expect(first.projects.map(\.footprintBytes) == [20,20])
    let next = engine.tick(10, [row(5, cwd: nil)])
    #expect(next.processes.first?.projectID == "b")
    #expect(next.processes.first?.runID == "inner")
}

@Test func correctionReassignmentAndReuse() {
    var engine = Engine()
    let worker = row(2)
    _ = engine.tick(0, [worker])
    engine.correct(worker.id, projectID: "b")
    let corrected = engine.tick(10, [row(2, bytes: 1000, cpu: 10)])
    #expect(corrected.processes.first?.evidence == .manual)
    #expect(corrected.processes.first?.cpuPercent == nil)
    #expect(corrected.projects[1].newWorkerBytes == 0)
    #expect(corrected.projects[1].continuingGrowthBytes == 0)
    let continuing = engine.tick(20, [row(2, bytes: 1010, cpu: 20)])
    #expect(continuing.projects[1].continuingGrowthBytes == 10)
    #expect(continuing.processes.first?.cpuPercent == 100)
    let replaced = engine.tick(30, [row(2, image: "other", bytes: 3000, cpu: 30)])
    #expect(replaced.processes[0].halfMinuteMedians.isEmpty)
    #expect(replaced.processes[0].cpuPercent == nil)
    #expect(replaced.processes[0].projectID == "b")
    let reused = engine.tick(40, [row(2, start: 135)])
    #expect(reused.processes.first?.evidence == .directory)
    #expect(reused.projects[0].newWorkerBytes == 10)
    #expect(reused.confirmedExits.isEmpty)
    #expect(engine.tick(50, [row(2, start: 135)]).confirmedExits == [worker.id])
}

@Test func absenceRequiresConfirmation() {
    var engine = Engine()
    let worker = row(2)
    _ = engine.tick(0, [worker])
    #expect(engine.tick(10, []).confirmedExits.isEmpty)
    #expect(engine.tick(20, [], complete: false).confirmedExits.isEmpty)
    #expect(engine.tick(30, []).confirmedExits.isEmpty)
    let denied = engine.tick(40, [], unreadable: [2])
    #expect(!denied.censusComplete && denied.confirmedExits.isEmpty)
    #expect(engine.tick(50, []).confirmedExits.isEmpty)
    #expect(engine.tick(60, []).confirmedExits == [worker.id])
}

@Test func burstExcludesInitialAndCatchUp() {
    var engine = Engine()
    let initial = (2...31).map { row($0, parent: 55, start: 95) }
    let new = (32...61).map { row($0, parent: 77, start: 105) }
    #expect(engine.tick(0, initial).projects[0].newWorkerCount == 0)
    let burst = engine.tick(10, initial + new).projects[0]
    #expect(burst.workerBurst && burst.newWorkerCount == 30 && burst.survivingWorkerCount == 30)
    #expect(burst.busiestParentPID == 77)
    #expect(engine.tick(20, Array(new.prefix(15))).projects[0].workerBurst)
    #expect(!engine.tick(30, Array(new.prefix(14))).projects[0].workerBurst)
    let catchUp = engine.tick(100, new)
    #expect(catchUp.projects[0].newWorkerCount == 0)
    #expect(catchUp.epoch == 1)
}

@Test func twoValidTicksAndOptionalCPU() {
    var engine = Engine()
    #expect(!engine.tick(0, [row(2, bytes: 101)]).projects[0].budgetExceeded)
    #expect(!engine.tick(10, [row(2, bytes: nil)]).projects[0].budgetExceeded)
    #expect(!engine.tick(20, [row(2, bytes: 101)]).projects[0].budgetExceeded)
    #expect(engine.tick(30, [row(2, bytes: 101)]).projects[0].budgetExceeded)
    engine.reset()
    for second in stride(from: 0, to: 300, by: 10) {
        _ = engine.tick(second, [row(2, cpu: Double(second * 2))])
    }
    let average = engine.tick(300, [row(2, cpu: 600)]).projects[0]
    #expect(average.cpuFiveMinutePercent == 200)
    #expect(!average.highCPU)
    #expect(engine.tick(310, [row(2, cpu: 620)], cpuAlerts: true).projects[0].highCPU)
}

@Test func growthStaysWithOneWorker() {
    var engine = Engine()
    var last: ProcessSnapshot?
    for time in stride(from: 0, through: 660, by: 10) {
        let rising = row(2, bytes: (512 + Int64(time / 30) * 512) << 20)
        let stable = row(3, cwd: "b", bytes: 12 << 30)
        last = engine.tick(time, [rising, stable])
    }
    #expect(last?.processes.map(\.fastGrowth) == [true, false])
    #expect(last?.processes.map(\.possibleLeak) == [true, false])
    #expect(last?.projects[1].budgetExceeded == false)
    let missing = engine.tick(670, [row(2, bytes: nil)])
    #expect(missing.processes[0].minuteLows.isEmpty)
    #expect(missing.projects[1].coverage == .partial)
    #expect(missing.projects[1].footprintBytes == nil)
}

@Test func staleDirectoryAndBudgetDoNotCarryAcrossMissingTicks() {
    var engine = Engine()
    let worker = row(2, bytes: 150)
    _ = engine.tick(0, [worker])
    #expect(engine.tick(10, [worker]).projects[0].budgetExceeded)
    for time in [20, 30, 40] {
        let denied = engine.tick(time, [], unreadable: [2])
        #expect(denied.projects[0].footprintBytes == nil)
        #expect(denied.projects[0].coverage == .partial)
        #expect(!denied.censusComplete)
        #expect(denied.confirmedExits.isEmpty)
    }
    let restored = engine.tick(50, [worker])
    #expect(!restored.projects[0].budgetExceeded)
    #expect(restored.projects[0].newWorkerCount == 0)
    #expect(restored.processes[0].cpuPercent == nil)
}
