import AppKit
import SwiftUI
import XCTest

@testable import Highwater

final class WindowTests: XCTestCase {
  @MainActor func testNativeTransition() async throws {
    guard ProcessInfo.processInfo.environment["HW_WINDOW_LIVE"] == "1" else {
      throw XCTSkip("Set HW_WINDOW_LIVE to test native Spaces transitions.")
    }
    let model = Monitor()
    model.demo = true
    model.replay(.overview)
    let panel = model.makeInspector()
    panel.center()
    panel.makeKeyAndOrderFront(nil)
    defer { panel.close() }
    for entering in [true, false] {
      let name =
        entering ? NSWindow.didEnterFullScreenNotification : NSWindow.didExitFullScreenNotification
      let event = expectation(forNotification: name, object: panel)
      panel.toggleFullScreen(nil)
      await fulfillment(of: [event], timeout: 7)
      XCTAssertEqual(panel.styleMask.contains(.fullScreen), entering)
      XCTAssertEqual(model.windowDelegate.hasControls, !entering)
    }
  }

  @MainActor func testTitleBarAndControls() throws {
    let model = Monitor()
    model.demo = true
    model.replay(.overview)
    let panel = model.makeInspector()

    panel.appearance = NSAppearance(named: .aqua)
    let host = try XCTUnwrap(panel.contentView)
    let frame = try XCTUnwrap(host.superview)
    frame.layoutSubtreeIfNeeded()
    model.windowDelegate.update(panel)
    let zoom = try XCTUnwrap(panel.standardWindowButton(.zoomButton))
    let control = zoom.convert(zoom.bounds, to: nil)
    let hit = frame.hitTest(
      NSPoint(x: 246, y: frame.bounds.height - model.windowDelegate.headerCenter))
    print(
      "Window geometry", control, model.windowDelegate.controlsWidth, frame.bounds, host.frame,
      "hit", String(describing: hit.map { type(of: $0) }))
    XCTAssertTrue(hit === host || hit?.isDescendant(of: host) == true)
    XCTAssertEqual(
      model.windowDelegate.headerCenter, frame.bounds.height - control.midY, accuracy: 2)
    XCTAssertGreaterThanOrEqual(model.windowDelegate.controlsWidth, control.maxX)
    XCTAssertLessThan(model.windowDelegate.controlsWidth, 100)
    func render(_ name: String) throws {
      frame.layoutSubtreeIfNeeded()
      if let output = ProcessInfo.processInfo.environment["HW_TEST_SCREEN_DIR"] {
        let rep = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(
          to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
      }
    }
    try render("Window")
    panel.contentView = NSHostingView(rootView: Inspector(model: model, showSide: false))
    try render("Collapsed")
    model.windowDelegate.windowDidEnterFullScreen(
      Notification(name: NSWindow.didEnterFullScreenNotification, object: panel))
    XCTAssertFalse(model.windowDelegate.hasControls)
    model.windowDelegate.windowDidExitFullScreen(
      Notification(name: NSWindow.didExitFullScreenNotification, object: panel))
    XCTAssertTrue(model.windowDelegate.hasControls)
    panel.close()
    XCTAssertNil(panel.contentView)
  }
}
