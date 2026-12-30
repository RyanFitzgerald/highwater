import AppKit
import RunKit
import SwiftUI
import XCTest

@testable import Highwater
@testable import ProcessKit

final class QuickTests: XCTestCase {
  func testQuietHoursRespectLocalTimeAndBoundaries() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = NotificationPreferences(defaults: defaults)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: -5 * 3600))
    func quiet(_ hour: Int, _ minute: Int = 0) -> Bool {
      let date = calendar.date(
        from: DateComponents(year: 2026, month: 1, day: 4, hour: hour, minute: minute))!
      return settings.isQuiet(at: date, calendar: calendar)
    }
    XCTAssertTrue(settings.privateAlerts)
    XCTAssertFalse(settings.recoveries)
    XCTAssertFalse(quiet(23))
    defaults.set(true, forKey: "quietHours")
    XCTAssertFalse(quiet(21, 59))
    XCTAssertTrue(quiet(22))
    XCTAssertTrue(quiet(6, 59))
    XCTAssertFalse(quiet(7))
    defaults.set(60, forKey: "quietStart")
    XCTAssertFalse(quiet(0, 59))
    XCTAssertTrue(quiet(1))
    XCTAssertFalse(quiet(7))
    defaults.set(60, forKey: "quietEnd")
    XCTAssertTrue(quiet(12))
  }

  @MainActor func testShortcutRequiresModifierAndPersistsDisabledState() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    XCTAssertEqual(SearchShortcut.stored(in: defaults).label, "⇧⌘H")
    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.shift],
        timestamp: 0, windowNumber: 0, context: nil, characters: "H",
        charactersIgnoringModifiers: "H", isARepeat: false, keyCode: 4))
    XCTAssertNil(SearchShortcut(event: event))
    var value = SearchShortcut()
    value.enabled = false
    defaults.set(try JSONEncoder().encode(value), forKey: "searchShortcut")
    XCTAssertEqual(SearchShortcut.stored(in: defaults).label, "Off")
  }

  @MainActor func testLocalSearchUsesCurrentIdentitiesAndReadOnlyResults() throws {
    let model = Monitor()
    model.demo = true
    model.replay(.memory)
    let node = try XCTUnwrap(model.workers.processRows(demo: true).first { $0.name == "node" })
    func results(_ input: String) -> [QuickResult] {
      QuickResult.results(QuickQuery(input), model: model, ports: [node.id: [3000]])
    }
    for text in ["What’s using port 3000?", ":3000", "localhost:3000", "3000"] {
      XCTAssertEqual(results(text).first?.id, "port-" + node.id.key)
      XCTAssertTrue(results(text).allSatisfy { $0.stop == nil })
      XCTAssertTrue(results(text).contains { $0.id == "parent-" + node.id.key })
    }
    XCTAssertTrue(results(":300").isEmpty)
    XCTAssertTrue(results("app Orca").contains { $0.id == "app-sample-orca" })
    XCTAssertTrue(results("node").contains { $0.id == "pid-" + node.id.key })
    XCTAssertTrue(results("atlas-web").contains { $0.id == "root-demo0" })
    XCTAssertTrue(results("changes since mark").contains { $0.id == "mark" })
    XCTAssertTrue(results("recent incidents").contains { $0.id.hasPrefix("incident-") })
    XCTAssertTrue(results("remaining workers").contains { $0.id == "workers" })
    XCTAssertTrue(results("do something arbitrary").isEmpty)
    XCTAssertNil(model.workers.inspected)
    try XCTUnwrap(results(":3000").first).open(model)
    XCTAssertEqual(model.workers.inspected?.id, node.id)
  }
}

extension QuickTests {
  @MainActor func testReviewLocalListenerAndStopOnlySelectedChild() async throws {
    let model = Monitor()
    model.active = true
    let collector = model.workers.collector
    var children = [Process]()
    defer {
      for child in children where child.isRunning {
        child.terminate()
        child.waitUntilExit()
      }
    }
    var rows = [ProcessKit.Reading]()
    for _ in 0..<2 {
      let fd = socket(AF_INET, SOCK_STREAM, 0)
      guard fd >= 0 else { throw POSIXError(.EMFILE) }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      var address = sockaddr_in()
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      address.sin_family = sa_family_t(AF_INET)
      address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
      let status = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      XCTAssertEqual(status, 0)
      XCTAssertEqual(listen(fd, 1), 0)
      let child = Process()
      child.executableURL = URL(fileURLWithPath: "/bin/sleep")
      child.arguments = ["45"]
      child.standardInput = handle
      try child.run()
      children.append(child)
      try handle.close()
      let live = await collector.inspect(pid: child.processIdentifier, projects: [])
      rows.append(ProcessKit.Reading(identity: try XCTUnwrap(live), bytes: nil, cpu: nil))
    }

    var engine = ProcessKit.Engine()
    model.workers.snapshot = engine.update(
      Census(rows: rows, listed: Set(rows.map(\.id.pid)), complete: true), scopes: [], date: Date(),
      now: 1)
    let ports = await collector.listeners(rows.map(\.identity))
    let id = rows[0].id
    let port = try XCTUnwrap(ports[id]?.first)
    let other = try XCTUnwrap(ports[rows[1].id]?.first)
    XCTAssertNotEqual(port, other)
    func search(_ query: String) -> [QuickResult] {
      QuickResult.results(QuickQuery(query), model: model, ports: ports)
    }
    XCTAssertEqual(search("sleep").compactMap(\.stop).count, 2)
    XCTAssertEqual(search("pid \(id.pid)").first?.stop?.id, id)
    let hit = try XCTUnwrap(search(":\(port)").first)
    let selection = try XCTUnwrap(hit.stop)
    XCTAssertEqual(selection.id, id)
    XCTAssertEqual(selection.requiredPorts, [port])
    if ProcessInfo.processInfo.environment["HW_TEST_CLICKS"] == "1" {
      try await verifyStopButton(model, port: port)
    }
    hit.open(model)
    XCTAssertEqual(model.workers.inspected?.requiredPorts, [port])
    XCTAssertTrue(children.allSatisfy(\.isRunning))
    let worker = try XCTUnwrap(model.workers.live.first { $0.id == id })
    let wrong = try XCTUnwrap(ManualStopTarget(worker, ports: [other], model: model))
    let rejected = await wrong.prepare(in: model)
    XCTAssertNil(rejected)
    let prepared = await selection.prepare(in: model)
    let review = try XCTUnwrap(prepared)
    XCTAssertEqual(review.ports, [port])
    model.reclaim.kept.insert(id)
    XCTAssertNil(search(":\(port)").first?.stop)
    let refused = await review.submit(.stop, in: model)
    XCTAssertEqual(refused, .refused)
    model.reclaim.kept.remove(id)
    XCTAssertTrue(children.allSatisfy(\.isRunning))
    let result = await review.submit(.stop, in: model)
    XCTAssertEqual(result, .exited)
    XCTAssertFalse(children[0].isRunning)
    XCTAssertTrue(children[1].isRunning)
    let surviving = await collector.listeners(rows.map(\.identity))
    XCTAssertNil(surviving[id])
    XCTAssertEqual(surviving[rows[1].id], [other])
  }
}

extension QuickTests {
  @MainActor private func verifyStopButton(_ model: Monitor, port: UInt16) async throws {
    model.workers.last = Date()
    let host = NSHostingView(
      rootView: QuickSearch(model: model).frame(width: 620, height: 480, alignment: .top))
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: host.fittingSize),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    window.alphaValue = 0.01
    window.orderBack(nil)
    try await Task.sleep(for: .milliseconds(150))
    func field(_ view: NSView) -> NSTextField? {
      if let input = view as? NSTextField, input.isEditable { return input }
      for child in view.subviews {
        if let input = field(child) { return input }
      }
      return nil
    }
    func capture(_ view: NSView, _ name: String) throws {
      guard let output = ProcessInfo.processInfo.environment["HW_TEST_SCREEN_DIR"] else { return }
      view.layoutSubtreeIfNeeded()
      let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
      view.cacheDisplay(in: view.bounds, to: rep)
      try rep.representation(using: .png, properties: [:])?.write(
        to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
    }
    let input = try XCTUnwrap(field(host))
    input.stringValue = ":\(port)"
    input.delegate?.controlTextDidChange?(
      Notification(name: NSControl.textDidChangeNotification, object: input))
    try await Task.sleep(for: .milliseconds(350))
    try capture(host, "QuickListener")
    for type in [NSEvent.EventType.leftMouseUp, .leftMouseDown] {
      let event = try XCTUnwrap(
        NSEvent.mouseEvent(
          with: type, location: NSPoint(x: 572, y: host.bounds.height - 103), modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
      if type == .leftMouseUp {
        NSApp.postEvent(event, atStart: true)
      } else {
        window.sendEvent(event)
      }
    }
    try await Task.sleep(for: .milliseconds(500))
    let sheet = try XCTUnwrap(window.attachedSheet)
    defer { window.endSheet(sheet) }
    XCTAssertNil(model.workers.inspected)
    try capture(try XCTUnwrap(sheet.contentView), "LocalStopReview")
  }
}
