import Foundation
import XCTest
@testable import RunKit

// Tests drive one monitor and its clock on one executor at a time.
final class Fixture: @unchecked Sendable {
    var now: TimeInterval = 0
    var peers = [Int32: VerifiedProcess]()
    var sent = [Int32]()
    var forced = [Int32]()
    var canSend = true
    var duringDelay: (() -> Void)?
    var after: Inspection?
    var absent = Set<Int32>()
    var denied = Set<Int32>()
    lazy var monitor: RunMonitor = {
        let system = RunSystem(inspect: { [unowned self] pid, _ in
            if !self.sent.isEmpty, let after = self.after { return after }
            if self.denied.contains(pid) { return .unknown }
            if self.absent.contains(pid) { return .exited }
            return self.peers[pid].map(Inspection.verified) ?? .unknown
        }, terminate: { [unowned self] in self.sent.append($0); return self.canSend },
           forceQuit: { [unowned self] in self.forced.append($0); return self.canSend },
           uptime: { [unowned self] in self.now }, delay: { [unowned self] in self.duringDelay?() })
        let monitor = RunMonitor(system: system)
        monitor.setProjects([RunProject(id: "a", path: "/repo"), RunProject(id: "b", path: "/repo/worktree")])
        return monitor
    }()
    var date: Date { Date(timeIntervalSince1970: now) }

    func id(_ pid: Int32) -> RunIdentity {
        RunIdentity(pid: pid, startSeconds: 1, startMicroseconds: UInt64(pid))
    }

    @discardableResult
    func worker(_ pid: Int32, _ parent: Int32 = 1, _ bytes: Int64? = 4, project: String? = "a",
                image: String = "node", shared: Bool = false, protected: Bool = false, manual: Bool = false,
                identity: RunIdentity? = nil) -> RunProcess {
        let identity = identity ?? id(pid)
        let path = project == "a" ? "/repo" : project == "b" ? "/repo/worktree/x" : "/elsewhere"
        peers[pid] = VerifiedProcess(identity: identity, parentPID: parent, image: image,
                                     executable: image, directory: path, restricted: protected)
        return RunProcess(identity: identity, parentPID: parent, name: image,
                          projectID: project, footprintBytes: bytes, shared: shared, protected: protected, manual: manual)
    }

    @discardableResult
    func register(_ pid: Int32 = 11001, project: String = "a", memory: Int64? = nil, disk: Int64? = nil) -> String {
        worker(pid, project: project, image: "highwater")
        let result = monitor.register(peer: peers[pid]!, memory: memory, disk: disk, at: date)
        XCTAssertNotNil(result)
        return result ?? ""
    }

    func tick(_ samples: [RunProcess], complete: Bool = true, exits: [RunIdentity] = []) {
        absent = Set(peers.keys).subtracting(samples.map { $0.identity.pid })
        monitor.observe(samples, complete: complete, at: date, confirmedExits: exits)
    }

    func disk(_ value: Int64?, epoch: String = "1") {
        monitor.observeDisk(projectID: "a", bytes: value, epoch: epoch, at: date)
    }
}

final class MonitorTests: XCTestCase {
    func testHandoffAndUnknownExit() {
        let f = Fixture()
        f.register()
        f.tick([f.worker(11001, 1, 100, image: "highwater")])
        XCTAssertEqual(f.monitor.summaries.first?.state, .pending)
        XCTAssertTrue(f.monitor.membership.isEmpty)
        f.tick([f.worker(11001)])
        XCTAssertEqual(f.monitor.summaries.first?.peakMemoryBytes, 4)
        XCTAssertEqual(f.monitor.registrations.count, 1)
        f.denied.insert(11001)
        f.tick([])
        f.tick([])
        XCTAssertEqual(f.monitor.summaries.first?.state, .running)
        f.denied.removeAll()
        f.tick([])
        f.tick([], complete: false)
        f.tick([])
        XCTAssertEqual(f.monitor.summaries.first?.state, .running)
        f.tick([])
        XCTAssertEqual(f.monitor.summaries.first?.state, .ended)
        f.register(11002)
        f.tick([], exits: [f.id(11002)])
        XCTAssertEqual(f.monitor.summaries.first?.state, .unsampled)
        XCTAssertNil(f.monitor.summaries.first?.peakMemoryBytes)
        f.monitor.clearHistory()
        XCTAssertTrue(f.monitor.summaries.isEmpty)
    }

    func testOverlapsNestedRegistrationAndWorktree() {
        let f = Fixture()
        f.disk(100)
        f.register()
        f.now = 1
        f.register(11002)
        f.register(11003, project: "b")
        let rows = [f.worker(11001, 1, 8), f.worker(11002, 11001, 12), f.worker(11003, 1, 11, project: "b"),
                    f.worker(11004, 11002, 2), f.worker(11005, 11001, 4), f.worker(11006, 11003, 9, project: "b")]
        f.tick(rows.reversed())
        f.disk(130)
        let runs = f.monitor.summaries
        XCTAssertEqual(runs.map(\.peakMemoryBytes), [20, 14, 12])
        XCTAssertEqual(runs.map(\.diskDeltaBytes), [nil, 30, 30])
        XCTAssertEqual(runs.map { $0.overlaps.count }, [0, 1, 1])
        XCTAssertEqual(f.monitor.membership.count, 6)
        let page = f.monitor.page(Wire.Request(operation: .status))
        XCTAssertEqual(page?.rows.compactMap(\.projectDiskBytes), [130])
        f.now = 5
        f.tick(Array(rows.dropFirst()), exits: [f.id(11001)])
        XCTAssertEqual(f.monitor.summaries[1].overlaps.first?.endedAt, f.date)
        f.disk(165)
        XCTAssertEqual(f.monitor.summaries.map(\.diskDeltaBytes), [nil, 65, 30])
        f.monitor.setProjects([RunProject(id: "b", path: "/repo/worktree")])
        XCTAssertEqual(f.monitor.summaries.count, 1)
    }

    func testBrowserSurvivorsRemainOneIncident() {
        let f = Fixture()
        let run = f.register()
        f.tick([f.worker(11001), f.worker(11002, 11001, 8, image: "playwright"),
                f.worker(11003, 11002, 12, image: "Chromium")])
        f.now = 10
        func survivors() -> [RunProcess] {
            [f.worker(11002, 1, 13, image: "playwright"), f.worker(11003, 11002, 20, image: "Chromium"),
             f.worker(11004, 1, 40, image: "Chromium"), f.worker(11005, 11003, 12)]
        }
        f.tick(survivors(), exits: [f.id(11001)])
        f.now = 129
        f.tick(survivors())
        XCTAssertTrue(f.monitor.summaries[0].issues.isEmpty)
        f.now = 130
        f.tick(survivors())
        let row = f.monitor.summaries[0]
        XCTAssertEqual(row.survivors.count, 2)
        XCTAssertEqual(row.survivors.first?.parentPID, 11001)
        XCTAssertEqual(row.issues, [.workersStillRunning])
        XCTAssertEqual(row.peakMemoryBytes, 24)
        XCTAssertEqual(row.survivorBytes, 33)
        f.tick([], complete: false)
        XCTAssertEqual(f.monitor.summaries[0].issues, [.workersStillRunning])
        f.monitor.keepRunning(runID: run)
        f.tick(survivors())
        XCTAssertTrue(f.monitor.summaries[0].issues.isEmpty)
        f.tick([])
        f.tick([])
        XCTAssertFalse(f.monitor.hasActiveRuns)
    }

    func testBudgetsGapsRecoveryAndPeak() {
        let f = Fixture()
        f.disk(100)
        f.now = 1
        f.register(memory: 10, disk: 20)
        f.disk(120)
        func sample(_ a: Int64?, _ b: Int64 = 1) {
            f.tick([f.worker(11001, 1, a), f.worker(11002, 11001, b)])
        }
        sample(9)
        sample(10)
        sample(nil)
        sample(11)
        XCTAssertEqual(f.monitor.summaries[0].issues, [.diskBudget])
        f.now = 6
        sample(1, 10)
        XCTAssertEqual(f.monitor.summaries[0].issues, [.memoryBudget, .diskBudget])
        XCTAssertEqual(f.monitor.summaries[0].peakMemoryBytes, 12)
        XCTAssertEqual(f.monitor.summaries[0].startingSampleAge, 1)
        f.disk(90)
        sample(1)
        for _ in 0..<6 { f.now += 10; sample(1) }
        f.disk(90)
        XCTAssertTrue(f.monitor.summaries[0].issues.isEmpty)
        XCTAssertEqual(f.monitor.summaries[0].peakDiskGrowthBytes, 20)
        XCTAssertEqual(f.monitor.summaries[0].diskDeltaBytes, -10)
        f.disk(130, epoch: "2")
        f.disk(160)
        XCTAssertNil(f.monitor.summaries[0].diskDeltaBytes)
        let g = Fixture()
        g.register(disk: 1)
        g.disk(100)
        g.tick([g.worker(11001)])
        XCTAssertNil(g.monitor.summaries[0].diskDeltaBytes)
        XCTAssertTrue(g.monitor.summaries[0].issues.isEmpty)
    }

    func testConflictsSharedLaunchersAndReusedPID() {
        let f = Fixture()
        f.register()
        f.tick([f.worker(11001), f.worker(11002, 11001, project: "b"),
                f.worker(11003, 11001, shared: true), f.worker(11004, 11003),
                f.worker(11005, 11001, manual: true), f.worker(11006, 11001, protected: true),
                f.worker(11007, 11008), f.worker(11008, 11007)])
        for pid: Int32 in 11002...11008 { XCTAssertNil(f.monitor.prepareStop(f.id(pid))) }
        XCTAssertNil(f.monitor.membership[f.id(11004)])
        XCTAssertNil(f.monitor.membership[f.id(11002)])
        let newID = RunIdentity(pid: 11001, startSeconds: 5, startMicroseconds: 0)
        f.tick([f.worker(11001, identity: newID)])
        XCTAssertTrue(f.monitor.membership.isEmpty)
        XCTAssertEqual(f.monitor.summaries[0].state, .ended)
        XCTAssertNil(f.monitor.prepareStop(newID))
    }

    func testStopRechecksAndConsumesTicket() async throws {
        for mutation in 0...6 {
            let f = Fixture()
            f.register()
            f.tick([f.worker(11001), f.worker(11002, 11001)])
            let ticket = try XCTUnwrap(f.monitor.prepareStop(f.id(11002)))
            switch mutation {
            case 0: f.worker(11002, 11001, image: "other")
            case 1: f.worker(11002, 11001, identity: RunIdentity(pid: 11002, startSeconds: 10, startMicroseconds: 1))
            case 2: f.worker(11002, 11001, project: "b")
            case 3: f.peers.removeAll()
            case 4: f.now = 16
            case 5: f.monitor.gap()
            default: f.tick([f.worker(11001), f.worker(11002, 11001, manual: true)])
            }
            let result = await f.monitor.stop(ticket)
            XCTAssertEqual(result, .refused)
            XCTAssertTrue(f.sent.isEmpty)
        }
        let f = Fixture()
        f.register()
        f.tick([f.worker(11001)])
        let ticket = try XCTUnwrap(f.monitor.prepareStop(f.id(11001)))
        let result = await f.monitor.stop(ticket)
        XCTAssertEqual(result, .stillRunning)
        let again = await f.monitor.stop(ticket)
        XCTAssertEqual(again, .refused)
        XCTAssertEqual(f.sent, [11001])
    }
}
