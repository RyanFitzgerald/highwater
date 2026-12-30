import AppKit
import RunKit
import SwiftUI
import XCTest

@testable import Highwater

final class ScreenTests: XCTestCase {
  @MainActor func testAppProcessNavigation() async throws {
    // Exercise real hit targets with a fixed demo layout in an offscreen window.
    try XCTSkipUnless(ProcessInfo.processInfo.environment["HW_TEST_CLICKS"] == "1")
    let model = Monitor()
    model.demo = true
    model.replay(.overview)
    model.page = .apps
    model.workers.appSelection = "sample-orca"
    let host = NSHostingView(rootView: Inspector(model: model).frame(width: 860, height: 1010))
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.appearance = NSAppearance(named: .darkAqua)
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    window.alphaValue = 0.01
    window.orderBack(nil)
    try await Task.sleep(for: .milliseconds(200))
    host.layoutSubtreeIfNeeded()
    func capture(_ name: String) throws {
      host.layoutSubtreeIfNeeded()
      let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: rep)
      if let output = ProcessInfo.processInfo.environment["HW_TEST_SCREEN_DIR"] {
        try rep.representation(using: .png, properties: [:])?.write(
          to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
      }
    }
    func click(_ y: CGFloat, x: CGFloat = 360) async throws {
      let events: [NSEvent.EventType] = [.leftMouseUp, .leftMouseDown]
      for type in events {
        let event = try XCTUnwrap(
          NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: 1010 - y), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        // Native segmented controls wait for the release in their own event loop.
        if type == .leftMouseUp {
          NSApp.postEvent(event, atStart: true)
        } else {
          window.sendEvent(event)
        }
      }
      try await Task.sleep(for: .milliseconds(160))
    }
    try capture("AppClickStart")
    try await click(513, x: 611)
    XCTAssertTrue(model.appOrder.ascending)
    try await click(513, x: 611)
    XCTAssertFalse(model.appOrder.ascending)
    model.page = .processes
    try await Task.sleep(for: .milliseconds(160))
    try await click(308, x: 703)
    XCTAssertEqual(model.processOrder.column, .cpu)
    XCTAssertFalse(model.processOrder.ascending)
    try await click(308, x: 703)
    XCTAssertTrue(model.processOrder.ascending)
    try capture("CPUAscending")
    model.page = .projects
    try await Task.sleep(for: .milliseconds(160))
    try await click(219, x: 664)
    XCTAssertTrue(model.projectOrder.ascending)
    model.page = .sessions
    model.window = window
    defer { model.window = nil }
    try await Task.sleep(for: .milliseconds(160))
    try await click(169, x: 774)
    XCTAssertEqual(model.sessions.agentOrder.column, .disk)
    XCTAssertFalse(model.sessions.agentOrder.ascending)
    try await click(210)
    let agent = try XCTUnwrap(model.workers.agents.live.first)
    XCTAssertEqual(model.sessions.agent, agent.id)
    try await click(285, x: 360)
    try capture("AgentCPU")
    try await click(550)
    let child = try XCTUnwrap(agent.session.members.first { $0.name == "node" })
    XCTAssertEqual(model.workers.inspected?.id, child.id)
    model.workers.inspected = nil
    model.sessions.agent = nil
    try await Task.sleep(for: .milliseconds(400))
    model.page = .apps
    model.workers.appSelection = "sample-orca"
    try await Task.sleep(for: .milliseconds(160))
    try capture("AppsBefore")
    try await click(727)
    try capture("AppsExpanded")
    try await click(795)
    let selected = try XCTUnwrap(model.workers.inspected)
    XCTAssertEqual(
      selected.id, model.workers.applications.apps.first?.members.first { $0.name == "node" }?.id)
    XCTAssertEqual(model.workers.appSelection, "sample-orca")
    let sheet = try XCTUnwrap(window.attachedSheet)
    window.endSheet(sheet)
  }

  @MainActor func testAgentSessionScreens() throws {
    let model = Monitor()
    model.demo = true
    model.replay(.overview)
    model.page = .sessions
    XCTAssertEqual(model.workers.agents.live.count, 3)
    try draw(
      Inspector(model: model).frame(width: 860, height: 570), name: "AgentsSmall", dark: true)
    let row = try XCTUnwrap(model.workers.agents.live.first)
    XCTAssertEqual(row.session.members.count, 2)
    model.sessions.agent = row.id
    try draw(
      Inspector(model: model).frame(width: 860, height: 570), name: "AgentDetail", dark: false)
    let worker = try XCTUnwrap(row.session.members.first { $0.name == "node" })
    let target = ProcessTarget(id: worker.id, name: worker.name)
    try draw(ProcessInspector(model: model, target: target), name: "AgentWorker", dark: true)
    model.sessions.selected = model.sessions.archive.first?.id
    XCTAssertNil(model.sessions.agent)
  }

  @MainActor func testApps() async throws {
    let model = Monitor()
    model.active = true
    model.safety.notifications = false
    defer { model.shutdown() }
    await model.workers.sample(model, force: true)
    try await Task.sleep(for: .milliseconds(400))
    await model.workers.sample(model, force: true)
    let usage = model.workers.applications
    let agents = model.workers.agents.live
    XCTAssertEqual(agents.map { $0.session.id }, usage.sessions.map(\.id))
    let observed = model.workers.live.filter { $0.diskBytesWritten != nil }.count
    XCTAssertGreaterThan(observed, 0)
    print(
      "LIVE AGENTS", agents.count, "with rates", agents.filter { $0.writeRate != nil }.count,
      "processes with disk counters", observed)
    let ids = usage.apps.flatMap { $0.members.map(\.id) }
    XCTAssertEqual(ids.count, Set(ids).count)
    XCTAssertTrue(model.roots.isEmpty)
    let rows = model.workers.processRows(demo: false)
    XCTAssertFalse(rows.isEmpty)
    XCTAssertEqual(rows.count, model.workers.live.count)
    XCTAssertTrue(Set(ids).isSubset(of: Set(rows.map(\.id))))
    let example = try XCTUnwrap(rows.first)
    XCTAssertTrue(example.matches(String(example.id.pid), ports: []))
    XCTAssertTrue(example.matches(":3000", ports: [3000]))
    XCTAssertFalse(example.matches(":3000", ports: [3001]))
    let target = example.target
    XCTAssertEqual(target.id, example.id)
    model.page = .processes
    let list = NSHostingView(rootView: Inspector(model: model).frame(width: 860, height: 570))
    list.layoutSubtreeIfNeeded()
    XCTAssertEqual(list.fittingSize.width, 860)
    let host = NSHostingView(rootView: ProcessInspector(model: model, target: target))
    XCTAssertLessThan(host.fittingSize.height, 560)
    for app in usage.apps + usage.agents
    where ["Orca", "ChatGPT", "T3 Code (Beta)", "Claude Code", "Codex"].contains(app.name) {
      print(
        "LIVE APPS", app.name, app.terminalCount, app.members.count, app.total.bytes ?? -1,
        app.agents.bytes ?? -1)
    }
    model.demo = true
    model.replay(.overview)
    model.page = .apps
    model.workers.appSelection = "sample-orca"
    try draw(Inspector(model: model).frame(width: 1096, height: 700), name: "Apps", dark: false)
    try draw(Inspector(model: model).frame(width: 860, height: 570), name: "AppsSmall", dark: true)
  }

  @MainActor func testStorageExplorerWithoutWatches() async throws {
    let files = FileManager.default
    let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: base) }
    let folder = base.appendingPathComponent("Workspace")
    for (i, name) in [
      ".git", "Photos.photoslibrary", ".cache", "Local.app", "build", "node_modules",
    ].enumerated() {
      let child = folder.appendingPathComponent(name)
      try files.createDirectory(at: child, withIntermediateDirectories: true)
      try Data(repeating: 1, count: 65536 << i).write(to: child.appendingPathComponent("data"))
    }
    let model = Monitor()
    defer { model.shutdown() }
    model.page = .storage
    model.safety.volumes = [
      Capacity(id: "main", name: "Macintosh HD", bytes: 96 << 30, home: true, totalBytes: 512 << 30)
    ]
    let scan = model.storageAnalysis
    XCTAssertNil(scan.report)
    XCTAssertNil(scan.scanning)
    scan.start(folder)
    model.page = .overview
    for _ in 0..<100 {
      if scan.scanning == nil { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    let report = try XCTUnwrap(scan.report)
    XCTAssertEqual(report.totals.files, 6)
    XCTAssertEqual(report.totals.categories.count, 6)
    XCTAssertTrue(model.roots.isEmpty)
    model.page = .storage
    try draw(
      Inspector(model: model).frame(width: 860, height: 570), name: "StorageScanSmall", dark: true)
    try draw(
      Inspector(model: model).frame(width: 1096, height: 740), name: "StorageScanWide", dark: false)
    if ProcessInfo.processInfo.environment["HW_TEST_CLICKS"] == "1" {
      let host = NSHostingView(rootView: Inspector(model: model).frame(width: 1096, height: 950))
      let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: host.fittingSize),
        styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      window.contentView = host
      window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
      window.alphaValue = 0.01
      window.orderBack(nil)
      try await Task.sleep(for: .milliseconds(180))
      for (x, y, name) in [
        (350, 667, "StorageSource"), (375, 590, "StorageFolders"), (460, 590, "StorageFiles"),
      ] {
        for type in [NSEvent.EventType.leftMouseUp, .leftMouseDown] {
          let event = try XCTUnwrap(
            NSEvent.mouseEvent(
              with: type, location: NSPoint(x: x, y: 950 - y),
              modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
              windowNumber: window.windowNumber,
              context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
          if type == .leftMouseUp {
            NSApp.postEvent(event, atStart: true)
          } else {
            window.sendEvent(event)
          }
        }
        try await Task.sleep(for: .milliseconds(160))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        if let output = ProcessInfo.processInfo.environment["HW_TEST_SCREEN_DIR"] {
          try rep.representation(using: .png, properties: [:])?.write(
            to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
        }
      }
    }
    scan.start(base)
    scan.stop()
    XCTAssertEqual(scan.report?.completed, report.completed)
    scan.start(folder)
    scan.clear()
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(scan.report)
    XCTAssertNil(scan.progress)
    XCTAssertNil(scan.scanning)
  }

  @MainActor func testProjectDetailAfterFirstScan() async throws {
    let files = FileManager.default
    let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: base) }
    let folder = base.appendingPathComponent("example")
    for (i, name) in ["src", ".git", "node_modules", ".build"].enumerated() {
      let child = folder.appendingPathComponent(name)
      try files.createDirectory(at: child, withIntermediateDirectories: true)
      try Data(repeating: 1, count: 65536 << i).write(to: child.appendingPathComponent("data"))
    }
    let model = Monitor()
    defer { model.shutdown() }
    let project = Root(path: folder.path)
    model.roots = [project]
    model.active = true
    model.connectDisk(inMemory: true)
    model.applyRoots(save: false)
    for _ in 0..<80 {
      if model.states[project.id]?.available == true { break }
      try await Task.sleep(for: .milliseconds(100))
    }
    let state = try XCTUnwrap(model.states[project.id])
    XCTAssertTrue(state.available)
    XCTAssertEqual(state.diagnostics?.largestFolders.count, 4)
    XCTAssertEqual(state.files, 4)
    XCTAssertEqual(state.directories, 5)
    XCTAssertEqual(model.delta(project), 0)
    model.page = .projects
    model.selection = project.id
    try draw(
      Inspector(model: model).frame(width: 860, height: 570), name: "ProjectDetail", dark: true)
  }

  @MainActor func testProjectSizesAndOrdering() throws {
    let model = Monitor()
    defer { model.shutdown() }
    model.demo = true
    model.replay(.overview)
    model.page = .projects
    let values: [Int64] = [2_197_274_624, 901_000_000, 2_197_274_625, 1_800_000_000, 1_000_000_000]
    for (root, value) in zip(model.roots, values) { model.states[root.id]?.total = value }
    XCTAssertEqual(model.sortedProjects(model.projectOrder).first, model.roots[2])
    model.projectOrder.select(.disk)
    XCTAssertEqual(model.sortedProjects(model.projectOrder).first, model.roots[1])
    let root = model.roots[1]
    model.states[root.id]?.health = "Warming"
    model.states[root.id]?.total = nil
    model.states[root.id]?.scannedBytes = 756_000_000
    model.states[root.id]?.directories = 12653
    XCTAssertNil(model.delta(root))
    try draw(
      Inspector(model: model).frame(width: 860, height: 570), name: "ProjectsSmall", dark: true)
    try draw(
      Inspector(model: model).frame(width: 1096, height: 700), name: "ProjectsWide", dark: false)
    model.page = .storage
    try draw(
      Inspector(model: model).frame(width: 1096, height: 700), name: "StorageGroups", dark: true)
  }

  @MainActor func testCleanupLayouts() throws {
    let model = Monitor()
    defer { model.shutdown() }
    model.capacity = 152 << 30
    model.safety.volumes = [
      Capacity(
        id: "main", name: "Macintosh HD", bytes: model.capacity, home: true, totalBytes: 512 << 30)
    ]
    model.safety.available["main", default: .init()].record(
      154 << 30, at: model.clock.addingTimeInterval(-60), epoch: 0)
    model.safety.available["main", default: .init()].record(152 << 30, at: model.clock, epoch: 0)
    for page in [Page.storage, .settings, .processes, .incidents, .sessions, .network] {
      model.page = page
      try draw(
        Inspector(model: model).frame(width: 860, height: 570), name: page.rawValue + "Bare",
        dark: true)
      try draw(
        Inspector(model: model).frame(width: 1096, height: 700), name: page.rawValue + "Light",
        dark: false)
    }
    for tab in [SettingsPage.Tab.folders, .privacy, .agents] {
      try draw(
        VStack(alignment: .leading, spacing: 16) { SettingsPage(model: model, initial: tab) }
          .frame(width: 590).padding(20).background(Color(nsColor: .windowBackgroundColor)),
        name: tab.rawValue, dark: true)
    }
    model.demo = true
    model.replay(.overview)
    let rows = model.workers.processRows(demo: true)
    XCTAssertEqual(rows.count, model.workers.applications.apps.flatMap(\.members).count)
    let row = try XCTUnwrap(rows.first { $0.name == "claude" })
    XCTAssertTrue(row.matches("Orca", ports: []))
    XCTAssertTrue(row.matches("Claude Code", ports: []))
    model.page = .processes
    try draw(
      Inspector(model: model).frame(width: 860, height: 570), name: "ProcessesSmall", dark: true)
    try draw(
      Inspector(model: model).frame(width: 1096, height: 700), name: "ProcessesWide", dark: false)
    try draw(
      ProcessInspector(model: model, target: row.target).background(
        Color(nsColor: .windowBackgroundColor)), name: "ProcessDetail", dark: true)
    model.replay(.overview)
    XCTAssertFalse(model.workers.processRows(demo: true).contains { $0.id == row.target.id })
    try draw(
      ProcessInspector(model: model, target: row.target).background(
        Color(nsColor: .windowBackgroundColor)), name: "ProcessGone", dark: false)
  }

  @MainActor func testWarmMenuRendering() throws {
    let model = Monitor()
    model.demo = true
    model.replay(.overview)
    var samples = [Double]()
    for i in 0...30 {
      try autoreleasepool {
        let start = ProcessInfo.processInfo.systemUptime
        let host = NSHostingView(rootView: Popover(model: model))
        let panel = NSWindow(
          contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
          backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        if i > 0 { samples.append((ProcessInfo.processInfo.systemUptime - start) * 1000) }
      }
    }
    print("30 warm popover renders p95 ms", samples.sorted()[28])
  }

  @MainActor func testHighwaterTwoLayouts() async throws {
    let model = Monitor()
    model.demo = true
    model.replay(.overview)
    for (page, title) in [
      (Page.overview, "Overview"), (.incidents, "Timeline"),
      (.power, "Power"), (.reclaim, "Reclaim"),
    ] {
      let screen = page == .power ? Monitor() : model
      if page == .power {
        screen.active = true
        screen.platform.start()
        for _ in 0..<100 where screen.platform.snapshot.sampledAt == nil {
          try await Task.sleep(for: .milliseconds(20))
        }
        screen.clock = Date()
        screen.power.tick(screen)
        XCTAssertNotNil(screen.power.current)
      }
      defer { if page == .power { screen.shutdown() } }
      screen.page = page
      try draw(
        Inspector(model: screen).frame(width: 1256, height: 816), name: title + "Dark",
        dark: true, maximumHeight: 816)
      try draw(
        Inspector(model: screen).frame(width: 860, height: 570), name: title + "Light", dark: false)
    }
  }

  @MainActor func testOtherLayouts() throws {
    let model = Monitor()
    for name in ["HWMuted", "HWActiveText", "HWRule"] {
      XCTAssertNotNil(NSColor(named: NSColor.Name(name)))
    }
    try draw(Inspector(model: model).frame(width: 1096, height: 700), name: "Welcome", dark: false)
    model.active = true
    model.roots = [Root(path: "/Samples/atlas-web")]
    model.page = .settings
    model.sessions.begin(model)
    defer { model.shutdown() }
    model.agentAccess.configure(.review, save: false)
    _ = model.agentAccess.answer(
      AgentRequest(tool: .propose, project: model.roots[0].id, action: .memory, gib: 4),
      current: nil, model: model)
    try draw(
      Inspector(model: model).frame(width: 860, height: 570), name: "AgentReview", dark: false)
    model.agentAccess.configure(.off, save: false)
    model.demo = true
    model.replay(.overview)
    model.page = .network
    try draw(Inspector(model: model).frame(width: 860, height: 570), name: "Network", dark: false)
    model.page = .overview
    try draw(
      Inspector(model: model, showSide: false).frame(width: 1096, height: 700),
      name: "FullCollapsed", dark: false)
  }
  @MainActor func testDemoScreens() async throws {
    let model = Monitor()
    model.demo = true
    for scenario in Scenario.allCases {
      model.replay(scenario)
      XCTAssertNil(model.disk)
      XCTAssertFalse(model.safety.notifications)
      if scenario == .disk { XCTAssertEqual(model.safety.decisions["sample"]?.etaMinutes, 15) }
      if scenario == .critical { XCTAssertEqual(model.symbol, "HighwaterMenuCritical") }
      if scenario == .recovered {
        XCTAssertTrue(model.flight.hasReturnSummary)
        XCTAssertTrue(model.safety.active.isEmpty)
        let alert = try XCTUnwrap(model.flight.history.first { $0.kind == .alert })
        XCTAssertEqual(alert.duration, 240)
        XCTAssertEqual(alert.memoryBytes, 43_700_000_000)
        XCTAssertEqual(model.hwSamples(.memory).map(\.bytes).max(), alert.memoryBytes)
        try draw(FlightAway(model: model), name: "Away", dark: true)
        model.page = .incidents
        try draw(
          Inspector(model: model).frame(width: 1096, height: 750), name: "RecoveredTimeline",
          dark: true)
        model.safety.selected = model.safety.records.first { $0.family == "pressure" }?.id
        try draw(
          Inspector(model: model).frame(width: 1096, height: 750), name: "PressureDetail",
          dark: false)
        model.safety.selected = nil
        model.page = .overview
      } else {
        XCTAssertFalse(model.flight.hasReturnSummary)
      }
      try draw(
        Inspector(model: model).frame(width: 1096, height: 700), name: scenario.rawValue,
        dark: scenario == .critical || scenario == .survivors)
      try draw(
        Popover(model: model).background(Color(nsColor: .windowBackgroundColor)),
        name: "Menu-" + scenario.rawValue, dark: scenario == .critical)
    }
  }
  @MainActor func draw(_ content: some View, name: String, dark: Bool, maximumHeight: CGFloat = 760)
    throws
  {
    let host = NSHostingView(rootView: content)
    let size = host.fittingSize
    XCTAssertGreaterThan(size.width, 300)
    XCTAssertLessThanOrEqual(size.height, maximumHeight)
    let panel = NSWindow(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered,
      defer: false)
    panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    panel.contentView = host
    host.layoutSubtreeIfNeeded()
    let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    if let output = ProcessInfo.processInfo.environment["HW_TEST_SCREEN_DIR"] {
      try rep.representation(using: .png, properties: [:])?.write(
        to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
    }
  }
}
