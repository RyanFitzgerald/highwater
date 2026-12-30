import AppKit
import DiskKit
import HighwaterCore
import InvestigationKit
import PlatformKit
import SwiftUI

enum Page: String, CaseIterable, Identifiable {
  case overview = "Overview"
  case projects = "Projects"
  case sessions = "Sessions"
  case apps = "Apps"
  case processes = "Processes"
  case storage = "Storage"
  case network = "Network"
  case power = "Power"
  case reclaim = "Reclaim"
  case incidents = "Incidents"
  case settings = "Settings"
  var id: Self { self }
  var icon: String {
    switch self {
    case .overview: "square.grid.2x2"
    case .projects: "folder"
    case .sessions: "terminal"
    case .apps: "macwindow.on.rectangle"
    case .processes: "waveform.path.ecg"
    case .storage: "internaldrive"
    case .network: "globe"
    case .power: "battery.75percent"
    case .reclaim: "square.stack.3d.up"
    case .incidents: "bell"
    case .settings: "gearshape"
    }
  }
}

struct Root: Codable, Identifiable, Hashable, Sendable {
  var id = UUID().uuidString
  let path: String
  var shared = false
  var exclusions: [String] = []
  var memoryLimit: Int64?
  var diskBaseline: Int64?
  var growthLimit: Int64?
  var diskLimit: Int64?
  var name: String { URL(fileURLWithPath: path).lastPathComponent }
}

struct FolderDelta: Identifiable, Codable, Sendable {
  let id: String
  let date: Date
  let bytes: Int64
  var direct: Int64?
  var files = 0
}

struct ProjectState {
  var total: Int64?
  var scannedBytes: Int64?
  var epoch: UUID?
  var updated: Date?
  var health = "Warming"
  var reason: String?
  var files = 0
  var directories = 0
  var diagnostics: DiskDiagnostics?
  var truncated = false
  var history = Series()
  var currentMemory: Int64?
  var memory = Series()
  var cpu: Double?
  var workers: Int?
  var changes = [FolderDelta]()
  var largeFiles = [DiskFile]()
  var largeFileFolder = ""
  func netFiles(since start: Date) -> Int {
    changes.lazy.filter { $0.date >= start }.reduce(0) { $0 + $1.files }
  }
  var available: Bool { health == "Live" }
}

@Observable @MainActor final class Monitor {
  static weak var current: Monitor?
  var roots = [Root]()
  var states = [String: ProjectState]()
  var volume = Series()
  var capacity: Int64?
  let quick = QuickControls()
  let flight = FlightRecorder()
  let weekly = WeeklyStorage()
  let detection = DetectionModel()
  let power = PowerModel()
  let reclaim = ReclaimModel()
  let dashboard = HWDashboardHistory()
  let agentAccess = AgentAccess()
  let storageAnalysis = StorageAnalysis()
  var sessions = Sessions()
  var transfers = Transfers()
  let platform = PlatformMonitor()
  let windowDelegate = InspectorDelegate()
  var workers = Workers()
  var safety = Safety()
  var pressure = "No warning observed"
  var range = Horizon.recent
  var page = Page.overview
  var projectOrder = TableOrder(column: .disk)
  var overviewOrder = TableOrder(column: .change)
  var storageOrder = TableOrder(column: .name, ascending: true)
  var listeningOnly = false
  var processOrder = TableOrder(column: .memory)
  var appOrder = TableOrder(column: .memory)
  var selection: String?
  var message: String?
  var removal: Root?
  var clock = Date()
  var gap = 0
  var active = false
  var demo = false
  var scenario = Scenario.overview
  var sampleWorkers = [InvestigationWorker]()
  @ObservationIgnored var window: NSWindow?
  @ObservationIgnored var disk: DiskMonitor?
  @ObservationIgnored var timer: Task<Void, Never>?
  @ObservationIgnored var lastVolume: Date?
  @ObservationIgnored var lastTick: (Date, Double)?
  @ObservationIgnored var observing = [NSObjectProtocol]()
  let support: URL
  let benchmark = CommandLine.arguments.contains("--benchmark-idle")
  let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
  init() {
    support =
      benchmark
      ? FileManager.default.temporaryDirectory.appendingPathComponent(
        "Highwater-benchmark-" + UUID().uuidString)
      : URL.applicationSupportDirectory.appending(
        path: "Highwater", directoryHint: .isDirectory)
    Self.current = self
  }
  var symbol: String { safety.symbol }
  var status: String {
    "Highwater, \(safety.top?.severity.rawValue ?? "monitoring"), \(safety.active.count) active issues, \(roots.count) folders"
  }
  var focused: Root? { roots.first { $0.id == selection } }
  func title(_ root: Root) -> String {
    roots.contains { $0.id != root.id && $0.name == root.name }
      ? URL(fileURLWithPath: root.path).deletingLastPathComponent().lastPathComponent + "/"
        + root.name : root.name
  }
  func start() {
    guard !active, !testing else { return }
    active = true
    if CommandLine.arguments.contains("--demo") {
      demo = true
      replay(.overview)
      open()
      return
    }
    let firstLaunch = !FileManager.default.fileExists(atPath: support.path)
    do {
      try FileManager.default.createDirectory(
        at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let url = support.appendingPathComponent("roots.json")
      if FileManager.default.fileExists(atPath: url.path) {
        roots = try JSONDecoder().decode([Root].self, from: Data(contentsOf: url))
      }
    } catch { message = "Cannot read the project list. Check access to Application Support." }
    platform.start()
    if benchmark {
      safety.notifications = false
      do {
        let project = support.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        try Data(repeating: 0x41, count: 65536).write(
          to: project.appendingPathComponent("test.log"))
        roots = [Root(path: project.path)]
      } catch {
        NSApp.terminate(nil)
        return
      }
      let full = CommandLine.arguments.contains("--benchmark-full")
      if CommandLine.arguments.contains("--benchmark-network") {
        Task { await transfers.set(true, model: self) }
      }
      Task {
        try? await Task.sleep(for: .seconds(full ? 630 : 50))
        if transfers.enabled {
          let snapshot = await transfers.monitor.snapshot()
          print("Network", snapshot.coverage.rawValue, "retries", snapshot.retries)
        }
        print(
          "Highwater idle sample", states.values.first?.health ?? "Missing",
          states.values.first?.total ?? -1, "bytes", workers.live.count, "processes",
          platform.snapshot.power.rawValue, "Low power", platform.snapshot.lowPowerMode, "Thermal",
          platform.snapshot.thermalState.rawValue)
        NSApp.terminate(nil)
      }
    } else if UserDefaults.standard.bool(forKey: "transferBeta") {
      Task { await transfers.set(true, model: self) }
    }
    if !benchmark {
      let mode = UserDefaults.standard.string(forKey: "agentMode") ?? ""
      agentAccess.configure(AgentAccess.Mode(rawValue: mode) ?? .off, save: false)
      let workerLimit = UserDefaults.standard.integer(forKey: "agentWorkerLimit")
      if (1...256).contains(workerLimit) { agentAccess.plan.limit = workerLimit }
      agentAccess.loadHistory(at: support.appendingPathComponent("agent-history.json"))
      sessions.begin(self)
    }
    safety.begin(self)
    weekly.start(self)
    connectDisk()
    applyRoots(save: false)
    let center = NSWorkspace.shared.notificationCenter
    for event in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
      observing.append(
        center.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
          let sleep = note.name == NSWorkspace.willSleepNotification
          Task { @MainActor in
            self?.power.interrupt(sleep: sleep)
            self?.interrupt(sleep: sleep)
          }
        })
    }
    startTimer()
    if roots.isEmpty { open() }
    if !benchmark { quick.start(self, firstLaunch: firstLaunch) }
  }
  func startTimer() {
    timer?.cancel()
    timer = Task { [weak self] in
      while !Task.isCancelled {
        await self?.tick()
        let delay = self?.nextTickDelay ?? 5
        try? await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(200))
      }
    }
  }
  var nextTickDelay: Double {
    guard window?.isVisible != true, !sessions.tracker.hasActiveRuns,
      safety.active.isEmpty, workers.detailStarted == nil
    else { return 5 }
    // Two ticks per census. Keep enough slack for the 15 s transfer ownership
    // window and four observations per 60 s memory trend bucket.
    return platform.snapshot.reduceBackgroundWork ? 6.75 : 6.25
  }
  func interrupt(sleep: Bool) {
    flight.flush(safety.journal)
    gap += 1
    flight.interrupt(sleep: sleep)
    agentAccess.invalidateAuthority()
    transfers.suspend(sleep)
    sessions.tracker.gap()
    workers.gap()
    safety.interrupt()
    pressure = "No warning observed"
    lastVolume = nil
    lastTick = nil
    capacity = nil
    for id in states.keys { states[id]?.health = "Paused" }
    if sleep {
      timer?.cancel()
      disk?.pause()
    } else {
      disk?.resume()
      startTimer()
    }
  }
  func tick() async {
    let now = Date()
    let uptime = ProcessInfo.processInfo.systemUptime
    if let (date, t) = lastTick, abs(now.timeIntervalSince(date) - (uptime - t)) > 3 {
      if transfers.enabled { await transfers.monitor.resetContinuity() }
      interrupt(sleep: false)
      return
    }
    lastTick = (now, uptime)
    clock = now
    if now.timeIntervalSince(lastVolume ?? .distantPast) >= safety.next - 1 {
      lastVolume = now
      let paths = roots.map(\.path)
      let readings = await Task.detached(priority: .utility) { Capacity.sample(paths: paths) }.value
      guard !Task.isCancelled else { return }
      safety.watch(readings, model: self)
    }
    weekly.tick(self)
    safety.observePressure(self)
    platform.sampleIfDue(
      quiet: window?.isVisible != true && !sessions.tracker.hasActiveRuns,
      incident: !safety.active.isEmpty)
    let generation = gap
    let thermal = platform.snapshot.thermalState
    await transfers.setThermalPause(thermal == .serious || thermal == .critical)
    guard generation == gap, active, !Task.isCancelled else { return }
    await workers.sample(self)
    guard generation == gap, active, !Task.isCancelled else { return }
    power.tick(self)
    dashboard.record(self)
    detection.tick(self)
    flight.tick(self)
    agentAccess.maintain(self)
    safety.minute(self)
  }
  func shutdown() {
    reclaim.cancel()
    storageAnalysis.clear()
    quick.shutdown()
    platform.stop()
    agentAccess.configure(.off, save: false)
    agentAccess.flushHistory()
    agentAccess.auditWriter.sync {}
    sessions.stop()
    flight.flush(safety.journal)
    safety.end()
    active = false
    timer?.cancel()
    disk?.stop()
    for token in observing { NSWorkspace.shared.notificationCenter.removeObserver(token) }
    observing.removeAll()
  }
  func applyRoots(save: Bool = true) {
    guard !demo else { return }
    if save {
      do {
        try JSONEncoder().encode(roots).write(
          to: support.appendingPathComponent("roots.json"), options: .atomic)
      } catch { message = "Highwater could not save the folder list." }
    }
    states = states.filter { pair in roots.contains { $0.id == pair.key } }
    sessions.set(roots)
    disk?.setRoots(roots.map { DiskRoot(id: $0.id, path: $0.path, exclusions: $0.exclusions) })
  }
  func receive(_ update: DiskSnapshot) {
    guard active, !demo, roots.contains(where: { $0.id == update.id }) else { return }
    var state = states[update.id] ?? ProjectState()
    state.diagnostics = update.diagnostics
    state.health = update.health.rawValue.capitalized
    state.reason = update.reason
    state.updated = update.lastUpdate
    state.scannedBytes = update.diagnostics.scannedBytes
    state.files = update.diagnostics.indexedFiles ?? 0
    state.directories = update.diagnostics.indexedDirectories
    if update.health == .live {
      if state.epoch != update.epoch {
        state.largeFiles = []
        state.truncated = false
        state.changes = []
        state.history = Series()
      }
      state.epoch = update.epoch
      state.total = update.totalBytes
      let now = update.lastUpdate ?? Date()
      state.history.record(update.totalBytes, at: now, epoch: gap)
      if !update.relocations.isEmpty {
        let moves = Dictionary(
          update.relocations.map { ($0.from, $0.to) }, uniquingKeysWith: { _, latest in latest })
        state.changes = state.changes.map { old in
          guard let path = moves[old.id] else { return old }
          return FolderDelta(
            id: path, date: old.date, bytes: old.bytes, direct: old.direct, files: old.files)
        }
      }
      if let change = update.changes.max(by: { $0.deltaBytes < $1.deltaBytes }) {
        state.largeFiles = change.largestFiles
        state.largeFileFolder = change.relativePath
      }
      state.changes.append(
        contentsOf: update.changes.map {
          FolderDelta(
            id: $0.relativePath, date: $0.time, bytes: $0.deltaBytes, direct: $0.directBytes,
            files: $0.fileCountDelta)
        })
      if state.changes.count > 4096 {
        state.truncated = true
        state.changes.removeFirst(state.changes.count - 4096)
      }
    }
    sessions.tracker.observeDisk(
      projectID: update.id, bytes: state.available ? state.total : nil,
      epoch: update.epoch.uuidString, at: update.lastUpdate ?? Date())
    states[update.id] = state
    if let root = roots.first(where: { $0.id == update.id }) { safety.evaluate(self, root: root) }
  }
  func delta(_ root: Root) -> Int64? {
    guard let state = states[root.id], state.available else { return nil }
    return state.history.delta(range, now: clock, mark: safety.mark?.projects[root.id])
  }
  func folders(_ root: Root) -> [FolderDelta] {
    let since =
      range == .mark
      ? (safety.mark?.at ?? clock) : clock.addingTimeInterval(-(range.seconds ?? 3600))
    var sums = [String: Int64]()
    var direct = [String: Int64]()
    for item in states[root.id]?.changes ?? [] where item.date >= since {
      sums[item.id, default: 0] += item.bytes
      direct[item.id] = item.direct
    }
    return sums.filter { $0.value != 0 }.map {
      FolderDelta(id: $0.key, date: since, bytes: $0.value, direct: direct[$0.key])
    }.sorted { $0.bytes > $1.bytes }
  }
  func reveal(_ root: Root, path: String = "") {
    guard !demo else { return }
    Task {
      let url = await Task.detached {
        Measure.revealable(path, root: URL(fileURLWithPath: root.path))
      }.value
      if let url {
        NSWorkspace.shared.activateFileViewerSelecting([url])
      } else {
        message = "This folder is no longer available. Select the project again."
      }
    }
  }
  func add(_ url: URL, shared: Bool = false) {
    let url = url.standardizedFileURL.resolvingSymlinksInPath()
    guard (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true,
      url.path != "/", !Measure.contains(url.path, root: support.path)
    else {
      message = "Choose a local project folder outside the Highwater data folder."
      return
    }
    if let old = roots.first(where: { $0.path == url.path }) {
      selection = old.id
      return
    }
    let root = Root(path: url.path, shared: shared)
    roots.append(root)
    if !testing && !UserDefaults.standard.bool(forKey: "asked") { safety.prompt = true }
    selection = root.id
    applyRoots()
  }
  func pick(shared: Bool = false) {
    guard !demo else { return }
    open(.projects)
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = true
    panel.prompt = shared ? "Watch shared folders" : "Add project"
    panel.begin { [weak self] result in
      if result == .OK { for url in panel.urls { self?.add(url, shared: shared) } }
    }
  }
  func remove(_ root: Root) {
    let runs = Set(sessions.archive.filter { $0.project == root.id }.map(\.id))
      .union(sessions.rows.filter { $0.projectID == root.id }.map(\.id))
    agentAccess.purge(project: root.id, runs: runs)
    reclaim.cancel()
    reclaim.scan = nil
    detection.preferences.overrides[root.id] = nil
    detection.reset()
    workers.agents = AgentActivity()
    transfers.remove(root.id)
    safety.purge(root.id)
    weekly.purge(root.id)
    roots.removeAll { $0.id == root.id }
    if selection == root.id { selection = nil }
    applyRoots()
  }
  func makeInspector() -> NSWindow {
    let panel = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1256, height: 816),
      styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    panel.title = "Highwater"
    panel.collectionBehavior.insert(.fullScreenPrimary)
    panel.toolbarStyle = .unified
    let toolbar = NSToolbar(identifier: "HighwaterInspector")
    toolbar.allowsUserCustomization = false
    toolbar.showsBaselineSeparator = false
    panel.toolbar = toolbar
    panel.titlebarAppearsTransparent = true
    panel.titleVisibility = .hidden
    panel.titlebarSeparatorStyle = .none
    panel.isReleasedWhenClosed = false
    panel.minSize = NSSize(width: 860, height: 570)
    panel.delegate = windowDelegate
    panel.contentView = NSHostingView(rootView: InspectorHost(model: self))
    panel.setContentSize(NSSize(width: 1256, height: 816))
    windowDelegate.update(panel)
    return panel
  }
  func open(_ target: Page? = nil, root: Root? = nil) {
    if let target {
      page = target
      selection = root?.id
    }
    if window == nil {
      let panel = makeInspector()
      panel.center()
      panel.setFrameAutosaveName("Inspector")
      window = panel
    }
    if window?.contentView == nil {
      window?.contentView = NSHostingView(rootView: InspectorHost(model: self))
    }
    if let window { windowDelegate.update(window) }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }
}

extension Monitor {
  func connectDisk(inMemory: Bool = false) {
    disk = DiskMonitor(databaseURL: inMemory ? nil : support.appendingPathComponent("index.sqlite"))
    {
      [weak self] update in
      Task { @MainActor in self?.receive(update) }
    }
  }
}

private struct InspectorHost: View {
  @Bindable var model: Monitor
  var body: some View {
    @Bindable var flight = model.flight
    Inspector(model: model)
      .quickSheets(model: model)
      .sheet(isPresented: $flight.showAway) { FlightAway(model: model) }
  }
}
