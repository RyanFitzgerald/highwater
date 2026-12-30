import XCTest

@testable import Highwater

final class ProtectionTests: XCTestCase {
  @MainActor func testVolumeIndependentOfProjects() async throws {
    let model = Monitor()
    model.safety.notifications = false
    let local = await Task.detached { Capacity.sample(paths: []) }.value
    XCTAssertNotNil(local.first?.bytes)
    let emergency = Capacity(id: "fixture", name: "Simulated", bytes: 1 << 30, home: true)
    model.safety.watch([emergency], model: model)
    XCTAssertEqual(model.capacity, 1 << 30)
    XCTAssertEqual(model.symbol, "HighwaterMenuCritical")
    XCTAssertEqual(model.safety.active.count, 1)
    model.safety.watch([], model: model)
    XCTAssertTrue(try XCTUnwrap(model.safety.top).stale)
  }
  @MainActor func testMarkDoesNotMove() async throws {
    let model = Monitor()
    let root = Root(path: "/fixture")
    model.roots = [root]
    var state = ProjectState()
    state.health = "Live"
    state.total = 100
    state.history.record(100, at: model.clock)
    model.states[root.id] = state
    model.safety.checkpoint(model)
    model.states[root.id]?.history.record(75, at: model.clock.addingTimeInterval(2))
    XCTAssertEqual(model.delta(root), -25)
  }
}
