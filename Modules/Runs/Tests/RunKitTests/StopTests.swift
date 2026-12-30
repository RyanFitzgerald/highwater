import Foundation
import XCTest
@testable import RunKit

final class StopTests: XCTestCase {
    func testForceRequiresSurvivalAndSeparateSingleUseTicket() async throws {
        let f = Fixture()
        f.register()
        let root = f.worker(11001)
        let child = f.worker(11002, 11001)
        f.tick([root, child])
        let key = child.identity
        XCTAssertNil(f.monitor.prepareStop(key, action: .forceQuit))
        let stop = try XCTUnwrap(f.monitor.prepareStop(key))
        f.duringDelay = { [unowned f] in
            f.now += 5
            f.tick([root, child])
            XCTAssertNil(f.monitor.prepareStop(key, action: .forceQuit))
            XCTAssertNil(f.monitor.prepareStop(key))
        }
        let result = await f.monitor.stop(stop)
        XCTAssertEqual(result, .stillRunning)
        XCTAssertEqual(f.sent, [11002])
        XCTAssertTrue(f.forced.isEmpty)
        XCTAssertNil(f.monitor.prepareStop(root.identity, action: .forceQuit))
        f.tick([root, child])
        XCTAssertTrue(f.monitor.summaries[0].workers[1].canForceQuit)
        let force = try XCTUnwrap(f.monitor.prepareStop(key, action: .forceQuit))
        let bulk = await f.monitor.stopSession([force])
        XCTAssertEqual(bulk[key], .refused)
        XCTAssertTrue(f.forced.isEmpty)
        f.duringDelay = { [unowned f] in f.after = .exited }
        let forced = await f.monitor.stop(force)
        XCTAssertEqual(forced, .exited)
        let replay = await f.monitor.stop(force)
        XCTAssertEqual(replay, .refused)
        XCTAssertEqual(f.forced, [11002])
        XCTAssertEqual(f.sent, [11002])
    }

    func testNoForceAfterFailedSendUnknownExitOrChangedProcess() async throws {
        for mutation in 0...6 {
            let f = Fixture()
            f.register()
            let key = f.id(11001)
            f.tick([f.worker(11001)])
            let ticket = try XCTUnwrap(f.monitor.prepareStop(key))
            switch mutation {
            case 0: f.canSend = false
            case 1: f.after = .unknown
            case 2: f.after = .exited
            case 3: f.duringDelay = { [unowned f] in f.worker(11001, image: "changed") }
            case 4: f.duringDelay = { [unowned f] in f.monitor.gap() }
            case 5: f.duringDelay = { [unowned f] in f.denied.insert(11001) }
            default:
                f.duringDelay = { [unowned f] in
                    f.worker(11001, identity: RunIdentity(pid: 11001, startSeconds: 2, startMicroseconds: 0))
                }
            }
            let result = await f.monitor.stop(ticket)
            XCTAssertNotEqual(result, .stillRunning)
            f.after = nil
            f.denied.removeAll()
            f.tick([f.worker(11001)])
            XCTAssertNil(f.monitor.prepareStop(key, action: .forceQuit))
            XCTAssertTrue(f.forced.isEmpty)
        }
    }

    func testForceRechecksAtConfirmation() async throws {
        for mutation in 0...8 {
            let f = Fixture()
            f.register()
            let key = f.id(11001)
            f.tick([f.worker(11001)])
            let ticket = try XCTUnwrap(f.monitor.prepareStop(key))
            _ = await f.monitor.stop(ticket)
            let force = try XCTUnwrap(f.monitor.prepareStop(key, action: .forceQuit))
            switch mutation {
            case 0: f.denied.insert(11001) // Native inspection refuses a credential mismatch.
            case 1: f.worker(11001, 7)
            case 2: f.worker(11001, image: "other")
            case 3: f.worker(11001, protected: true)
            case 4: f.tick([f.worker(11001, shared: true)])
            case 5: f.monitor.setProjects([])
            case 6: f.now = 16
            case 7: f.worker(11001, identity: RunIdentity(pid: 11001, startSeconds: 2, startMicroseconds: 0))
            default:
                f.peers[11001] = VerifiedProcess(identity: key, parentPID: 1, image: "node",
                    executable: "node", directory: "/repo/new-location", restricted: false)
            }
            let result = await f.monitor.stop(force)
            XCTAssertEqual(result, .refused)
            XCTAssertTrue(f.forced.isEmpty)
        }
    }

    func testFailedInspectionRevokesOpenReviewEvenIfAccessReturns() async throws {
        let f = Fixture()
        let run = f.register()
        let key = f.id(11001)
        f.tick([f.worker(11001)])
        let ticket = try XCTUnwrap(f.monitor.prepareStop(key))
        _ = await f.monitor.stop(ticket)
        let force = try XCTUnwrap(f.monitor.prepareStop(key, action: .forceQuit))
        f.denied.insert(11001)
        XCTAssertTrue(f.monitor.prepareSessionStop(runID: run).isEmpty)
        f.denied.removeAll()
        f.tick([f.worker(11001)])
        let result = await f.monitor.stop(force)
        XCTAssertEqual(result, .refused)
        XCTAssertNil(f.monitor.prepareStop(key, action: .forceQuit))
        XCTAssertTrue(f.forced.isEmpty)
    }

    func testSessionSelectionOnlyAndOneWaitForVerifiedRequests() async throws {
        let f = Fixture()
        let run = f.register()
        let rows = [f.worker(11001), f.worker(11002, 11001), f.worker(11003, 11001),
                    f.worker(11004, 11001), f.worker(11005, 11001, shared: true),
                    f.worker(11006, 11001, manual: true), f.worker(11007, 11001, project: "b")]
        f.tick(rows)
        let tickets = f.monitor.prepareSessionStop(runID: run)
        XCTAssertEqual(tickets.map(\.identity.pid), [11001, 11002, 11003, 11004])
        XCTAssertTrue(tickets[0].isRoot)
        XCTAssertTrue(f.sent.isEmpty)
        f.tick(rows + [f.worker(11008, 11001)])
        f.denied.insert(11003)
        var waits = 0
        f.duringDelay = { waits += 1 }
        let result = await f.monitor.stopSession(tickets.filter { $0.identity.pid != 11002 })
        XCTAssertEqual(waits, 1)
        XCTAssertEqual(f.sent, [11004, 11001])
        XCTAssertEqual(result, [f.id(11004): .stillRunning, f.id(11001): .stillRunning, f.id(11003): .refused])
        XCTAssertTrue(f.forced.isEmpty)
    }

    func testOnlyKnownSurvivorsAndNewReviewAfterRootExits() async {
        let f = Fixture()
        let run = f.register()
        f.tick([f.worker(11001), f.worker(11002, 11001), f.worker(11003, 11002),
                f.worker(11004, 11001, shared: true)])
        let beforeExit = f.monitor.prepareSessionStop(runID: run)
        f.tick([f.worker(11002), f.worker(11003, 11002), f.worker(11004, shared: true),
                f.worker(11005, 11002)], exits: [f.id(11001)])
        let stale = await f.monitor.stopSession(beforeExit)
        XCTAssertTrue(stale.values.allSatisfy { $0 == .refused })
        XCTAssertTrue(f.sent.isEmpty)
        let cleanup = f.monitor.prepareSessionStop(runID: run)
        XCTAssertEqual(cleanup.map(\.identity.pid), [11002, 11003])
        f.worker(11002, image: "changed")
        let result = await f.monitor.stopSession(cleanup)
        XCTAssertEqual(result, [f.id(11002): .refused, f.id(11003): .stillRunning])
        XCTAssertEqual(f.sent, [11003])
    }

    func testRejectMixedOrDuplicateTicketsAndInterruptedMonitoring() async {
        let f = Fixture()
        let first = f.register()
        let second = f.register(11002)
        let rows = [f.worker(11001), f.worker(11002)]
        f.tick(rows)
        let a = f.monitor.prepareSessionStop(runID: first)
        let b = f.monitor.prepareSessionStop(runID: second)
        for selection in [a + b, a + a, []] {
            let result = await f.monitor.stopSession(selection)
            XCTAssertTrue(result.values.allSatisfy { $0 == .refused })
        }
        f.now = 16
        f.tick(rows)
        let stale = await f.monitor.stopSession(a)
        XCTAssertEqual(stale[f.id(11001)], .refused)
        XCTAssertTrue(f.sent.isEmpty)
    }
}
