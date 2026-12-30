import Foundation
import XCTest
@testable import RunKit

final class ManualStopTests: XCTestCase {
    private let image = UUID().uuidString.lowercased()
    private let pid: Int32 = 11002

    private func review(_ f: Fixture) -> ManualProcessStop? {
        ManualProcessStop(f.id(pid), parentPID: 11001, executableID: image, system: f.monitor.system)
    }

    func testRequiresSurvivalAndSeparateConfirmation() async throws {
        let f = Fixture()
        f.worker(pid, 11001, image: image + ".123")
        let request = try XCTUnwrap(review(f))
        let premature = await request.submit(.forceQuit)
        XCTAssertEqual(premature, .refused)
        let result = await request.submit(.stop)
        XCTAssertEqual(result, .stillRunning)
        XCTAssertEqual(f.sent, [pid])
        XCTAssertTrue(f.forced.isEmpty)
        f.duringDelay = { [unowned f] in f.after = .exited }
        let forced = await request.submit(.forceQuit)
        XCTAssertEqual(forced, .exited)
        let duplicate = await request.submit(.forceQuit)
        XCTAssertEqual(duplicate, .refused)
        XCTAssertEqual(f.forced, [pid])
    }

    func testRejectsChangedOrExpiredSelections() async throws {
        for mutation in 0...5 {
            let f = Fixture()
            f.worker(pid, 11001, image: image + ".123", protected: true)
            XCTAssertNil(review(f))
            f.worker(pid, 11001, image: image + ".123")
            let request = try XCTUnwrap(review(f))
            switch mutation {
            case 0: f.now += 61
            case 1: f.worker(pid, 11001, image: image + ".456")
            case 2: f.worker(pid, 11000, image: image + ".123")
            case 3: f.denied.insert(pid)
            case 4: f.worker(pid, 11001, image: image + ".123", identity:
                RunIdentity(pid: pid, startSeconds: 2, startMicroseconds: 0))
            default: f.absent.insert(pid)
            }
            let result = await request.submit(.stop)
            XCTAssertEqual(result, .refused)
            XCTAssertTrue(f.sent.isEmpty)
            XCTAssertTrue(f.forced.isEmpty)
        }
    }

    func testForceRechecksExactProcessAndDoesNotRetry() async throws {
        let f = Fixture()
        f.worker(pid, 11001, image: image + ".123")
        let request = try XCTUnwrap(review(f))
        let first = await request.submit(.stop)
        XCTAssertEqual(first, .stillRunning)
        f.worker(pid, 11001, image: image + ".456")
        let force = await request.submit(.forceQuit)
        XCTAssertEqual(force, .refused)
        f.worker(pid, 11001, image: image + ".123")
        let retry = await request.submit(.forceQuit)
        XCTAssertEqual(retry, .refused)
        XCTAssertTrue(f.forced.isEmpty)
    }
}
