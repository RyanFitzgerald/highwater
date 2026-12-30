import SwiftUI
import XCTest

@testable import Highwater

final class TransferTests: XCTestCase {
  @MainActor func testDisabledAndIsolated() async throws {
    let model = Monitor()
    model.active = true
    let initial = await model.transfers.monitor.snapshot()
    XCTAssertEqual(initial.coverage.rawValue, "disabled")
    XCTAssertNil(initial.helperPID)
    XCTAssertNil(initial.interval)
    model.demo = true
    await model.transfers.set(true, model: model)
    XCTAssertFalse(model.transfers.enabled)
    await model.transfers.retry()
    XCTAssertNil(model.transfers.latest)
    model.demo = false
    await model.transfers.set(false, model: model)
    XCTAssertNil(model.transfers.latest?.helperPID)
    XCTAssertEqual(model.transfers.latest?.coverage.rawValue, "disabled")
    await model.transfers.monitor.shutdown()
  }

  @MainActor func testNetworkWithoutProjects() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["HW_TEST_NETWORK"] == "1")
    let model = Monitor()
    try XCTSkipUnless(model.testing)
    model.active = true
    model.safety.notifications = false
    XCTAssertTrue(model.roots.isEmpty)
    try render(model, name: "Disabled", width: 595, dark: false)
    await model.transfers.set(true, model: model)
    defer { model.shutdown() }
    do {
      XCTAssertEqual(model.transfers.latest?.coverage.rawValue, "warming")
      try render(model, name: "Warming", width: 835, dark: true)
      for _ in 0..<10 {
        try await Task.sleep(for: .seconds(5))
        await model.workers.sample(model, force: true)
        if model.transfers.latest?.coverage.rawValue == "unavailable" { break }
        if let interval = model.transfers.latest?.interval, !interval.apps.isEmpty { break }
      }
      let snapshot = try XCTUnwrap(model.transfers.latest)
      let interval = try XCTUnwrap(snapshot.interval, snapshot.reason ?? "No sample")
      XCTAssertTrue(snapshot.projects.isEmpty && snapshot.runs.isEmpty && snapshot.alerts.isEmpty)
      XCTAssertTrue((12...18).contains(interval.seconds))
      print("Measured app groups", interval.apps.count)
      try render(model, name: "LiveSmall", width: 595, dark: false)
      try render(model, name: "Live", width: 835, dark: true)
    } catch {
      await model.transfers.monitor.shutdown()
      throw error
    }
    await model.transfers.set(false, model: model)
    XCTAssertNil(model.transfers.latest?.interval)
    XCTAssertNil(model.transfers.latest?.helperPID)
    await model.transfers.monitor.shutdown()
  }

  @MainActor private func render(_ model: Monitor, name: String, width: CGFloat, dark: Bool) throws
  {
    let content = VStack(alignment: .leading, spacing: 16) { NetworkView(model: model) }
      .frame(width: width).foregroundStyle(Color.ink).monospacedDigit().tint(Color.current)
      .padding(16).background(Color(nsColor: .windowBackgroundColor))
    let host = NSHostingView(rootView: content)
    let size = host.fittingSize
    XCTAssertEqual(size.width, width + 32, accuracy: 1)
    XCTAssertLessThan(size.height, 850)
    guard let directory = ProcessInfo.processInfo.environment["HW_TEST_SCREEN_DIR"] else { return }
    let panel = NSWindow(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
      backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    defer { panel.close() }
    panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    panel.contentView = host
    host.layoutSubtreeIfNeeded()
    let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: image)
    try image.representation(using: .png, properties: [:])?.write(
      to: URL(fileURLWithPath: directory).appendingPathComponent("Network" + name + ".png"))
  }
}
