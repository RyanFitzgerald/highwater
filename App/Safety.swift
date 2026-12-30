import AppKit
import DiskKit
import Foundation
import HighwaterCore
import SafetyKit
import SwiftUI
import UserNotifications

struct Capacity: Sendable {
  let id: String
  let name: String
  let bytes: Int64?
  let home: Bool
  var totalBytes: Int64? = nil
  static func sample(paths: [String]) -> [Capacity] {
    var result: [Capacity] = []
    var seen = Set<String>()
    for (index, url)
      in ([FileManager.default.homeDirectoryForCurrentUser] + paths.map { URL(fileURLWithPath: $0) })
      .enumerated()
    {
      guard
        let info = try? url.resourceValues(forKeys: [
          .volumeUUIDStringKey, .volumeNameKey, .volumeAvailableCapacityKey,
          .volumeTotalCapacityKey, .volumeIsLocalKey,
        ]),
        info.volumeIsLocal == true
      else { continue }
      let key = info.volumeUUIDString ?? (index == 0 ? "home" : "")
      guard !key.isEmpty, seen.insert(key).inserted else { continue }
      result.append(
        Capacity(
          id: key, name: info.volumeName ?? "Volume",
          bytes: info.volumeAvailableCapacity.map(Int64.init), home: index == 0,
          totalBytes: info.volumeTotalCapacity.map(Int64.init)))
    }
    return result
  }
}

final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate, Sendable {
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
  ) async {
    let id = response.notification.request.identifier
    await MainActor.run { Monitor.current?.showIncident(id) }
  }
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions { [.banner, .list] }
}

final class Journal: @unchecked Sendable {
  let queue = DispatchQueue(label: "Highwater.history", qos: .utility)
  var store: HistoryStore?
  var onError: (@MainActor @Sendable () -> Void)?
  func start(url: URL, loaded: @escaping @MainActor @Sendable ([Incident], Mark?, [HistoryEvent]) -> Void) {
    queue.async {
      do {
        let store = try HistoryStore(url: url)
        self.store = store
        do { try store.maintain() } catch { self.failure() }
        let incidents = (try? store.incidents(since: Date().addingTimeInterval(-14 * 86400))) ?? []
        let mark = try? store.mark(at: Date())
        let events = (try? store.replay(at: Date())) ?? []
        Task { @MainActor in loaded(incidents, mark, events) }
      } catch { self.failure() }
    }
  }
  func write(_ job: @escaping @Sendable (HistoryStore) throws -> Void) {
    queue.async { if let store = self.store { do { try job(store) } catch { self.failure() } } }
  }
  private func failure() { Task { @MainActor in self.onError?() } }
  func finish() { queue.sync { store = nil } }
}

@Observable @MainActor final class Safety {
  var volumes = [Capacity]()
  var decisions = [String: VolumeDecision]()
  var available = [String: Series]()
  var next: Double = 30
  var active = [Incident]()
  var records = [Incident]()
  var selected: String?
  var mark: Mark?
  var notifications = UserDefaults.standard.bool(forKey: "alerts")
  var reserves = UserDefaults.standard.dictionary(forKey: "reserves") as? [String: Int] ?? [:]
  var workspace: [URL] = []
  var prompt = false
  var askReset = false
  var failed = false
  var usage: Int64?
  var notices = 0
  @ObservationIgnored var engine = AlertEngine()
  @ObservationIgnored var pressure = PressureRule()
  @ObservationIgnored var level: PressureLevel?
  @ObservationIgnored var source: DispatchSourceMemoryPressure?
  @ObservationIgnored let router = NotificationRouter()
  @ObservationIgnored let journal = Journal()
  @ObservationIgnored var volumeRules = [String: VolumeRule]()
  @ObservationIgnored var growth = [String: GrowthRule]()
  @ObservationIgnored var lastPersist = Date.distantPast
  @ObservationIgnored var lastMaintain = Date.distantPast
  @ObservationIgnored var pendingNotice: Task<Void, Never>?
  var top: Incident? { active.first }
  var symbol: String {
    switch top?.severity {
    case .critical: "HighwaterMenuCritical"
    case .warning: "HighwaterMenuWarning"
    default: "HighwaterMenu"
    }
  }
  @ObservationIgnored weak var monitor: Monitor?
  func begin(_ model: Monitor) {
    monitor = model
    let generation = model.flight.generation
    journal.onError = { [weak self] in self?.failed = true }
    journal.start(url: model.support.appendingPathComponent("history.sqlite")) {
      [weak self, weak model] previous, mark, events in
      guard let self, let model, generation == model.flight.generation else { return }
      model.flight.restore(events, journal: self.journal)
      let merged =
        self.records + previous.filter { old in !self.records.contains { $0.id == old.id } }
      self.restoreIncidents(merged)
      self.mark = mark
      self.mark?.coverage = .partial
    }
    UNUserNotificationCenter.current().delegate = router
    let stream = DispatchSource.makeMemoryPressureSource(
      eventMask: [.normal, .warning, .critical], queue: .main)
    stream.setEventHandler { [weak self, weak model] in
      guard let self, let model, let event = self.source?.data else { return }
      level = event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal
      model.pressure = level == .critical ? "Critical" : level == .warning ? "Warning" : "Normal"
      observePressure(model)
    }
    self.source = stream
    stream.resume()
  }
  func restoreIncidents(_ merged: [Incident]) {
    engine = AlertEngine(restoring: merged)
    active = engine.active
    // Reconcile restored warnings with the engine before offering any live actions.
    // An earlier launch may have left a superseded open row for the same scope.
    let current = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0) })
    records = Array(merged.compactMap { $0.isActive ? current[$0.id] : $0 }.prefix(500))
  }
  func enable(_ value: Bool) {
    UserDefaults.standard.set(true, forKey: "asked")
    notifications = false
    UserDefaults.standard.set(false, forKey: "alerts")
    if value {
      Task {
        notifications =
          (try? await UNUserNotificationCenter.current().requestAuthorization(options: [
            .alert, .sound,
          ])) == true
        UserDefaults.standard.set(notifications, forKey: "alerts")
        if !notifications {
          Monitor.current?.message =
            "Notifications are off. Allow Highwater in System Settings to receive alerts outside the app."
        }
      }
    }
  }
  func notify(_ item: Incident) {
    notices += 1
    let content = UNMutableNotificationContent()
    content.title = item.state == .resolved ? "Highwater incident resolved" :
      (item.severity == .critical ? "Critical Highwater alert" : "Highwater warning")
    content.body =
      !NotificationPreferences().privateAlerts && item.isActive && item.family == "volume"
      ? "\(Measure.bytes(item.measured)) available. Check disk space."
      : "Open Highwater to review this change."
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: item.id, content: content, trigger: nil),
      withCompletionHandler: nil)
  }
  func accept(
    _ signal: Signal, _ family: String, _ scope: String, project: String? = nil, now: Date = Date(),
    uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) {
    let preferences = NotificationPreferences()
    let allowed = !preferences.isQuiet(at: now)
      && monitor?.detection.allowsNotification(family, project: project, at: now) != false
    let decision = engine.evaluate(
      signal, family: family, scopeID: scope, at: now, uptime: uptime, projectID: project,
      notificationsEnabled: notifications && (signal.severity == .critical || allowed))
    guard let item = decision.incident else { return }
    if decision.changed { save(item) }
    if decision.changed, item.state == .resolved, item.severity != .none, notifications,
      preferences.recoveries, allowed, item.lastNotified != nil,
      (item.snoozedUntil ?? .distantPast) <= now, item.snoozedRunID == nil {
      notify(item)
    }
    if decision.shouldNotify {
      if item.severity == .critical {
        pendingNotice?.cancel()
        pendingNotice = nil
        notify(item)
      } else if pendingNotice == nil {
        pendingNotice = Task { [weak self] in
          do { try await Task.sleep(for: .seconds(2)) } catch { return }
          self?.pendingNotice = nil
          if let self, notifications, active.contains(where: { $0.id == item.id }),
            !NotificationPreferences().isQuiet(at: Date()) { notify(item) }
        }
      }
    }
  }
  func save(_ item: Incident) {
    active = engine.active
    records.removeAll { $0.id == item.id }
    if item.state != .pending { records.insert(item, at: 0) }
    if records.count > 500 { records.removeLast() }
    journal.write { try $0.save(item) }
    monitor?.flight.observe(item, journal: journal)
  }
  func snooze(_ item: Incident, seconds: Double) {
    if let updated = engine.snooze(id: item.id, until: Date().addingTimeInterval(seconds)) {
      save(updated)
    }
  }
  func observePressure(_ model: Monitor) {
    let result = pressure.observe(level, at: ProcessInfo.processInfo.systemUptime, epoch: model.gap)
    if result.refreshProcesses { Task { await model.workers.sample(model, force: true) } }
    accept(result.signal, "pressure", "system")
  }
  func watch(_ samples: [Capacity], model: Monitor) {
    next = 30
    let t = ProcessInfo.processInfo.systemUptime
    for old in volumes where !samples.contains(where: { $0.id == old.id }) {
      volumeRules[old.id] = nil
      decisions[old.id] = nil
      accept(Signal(.missing), "volume", old.id)
    }
    volumes = samples
    for entry in samples {
      let reserve = Int64(reserves[entry.id] ?? 10) << 30
      volumeRules[entry.id, default: VolumeRule()].reserveBytes = reserve
      let v = volumeRules[entry.id, default: VolumeRule()].observe(
        availableBytes: entry.bytes, at: t, epoch: model.gap)
      decisions[entry.id] = v
      if let bytes = entry.bytes {
        available[entry.id, default: Series()].record(bytes, at: model.clock, epoch: model.gap)
      }
      next = min(next, v.nextSampleSeconds)
      accept(v.signal, "volume", entry.id)
      if v.fastLossBytes != nil { model.disk?.refreshActiveDirectories() }
    }
    model.capacity = samples.first(where: { $0.home })?.bytes
    if let capacity = model.capacity {
      model.volume.record(capacity, at: model.clock, epoch: model.gap)
    }
  }
  func evaluate(_ model: Monitor, root: Root) {
    let id = root.id
    guard let state = model.states[id], state.available, let total = state.total else {
      accept(Signal(.missing), "growth", id, project: id)
      return
    }
    let t = ProcessInfo.processInfo.systemUptime
    let shortLimit = root.growthLimit ?? (2 << 30)
    growth[id, default: GrowthRule()].fiveMinuteBytes = shortLimit
    let result = growth[id, default: GrowthRule()].observe(
      totalBytes: total, at: t, epoch: state.epoch?.hashValue ?? 0)
    var signal = result.signal
    if let latest = state.changes.last, model.clock.timeIntervalSince(latest.date) < 300 {
      for (seconds, limit) in [(300.0, shortLimit), (3600.0, Int64(10) << 30)] {
        let cutoff = model.clock.addingTimeInterval(-seconds)
        var byPath = [String: Int64]()
        for change in state.changes where change.date >= cutoff {
          byPath[change.id, default: 0] += change.bytes
        }
        if let largest = byPath.values.max(), largest >= limit {
          signal = Signal(
            .trigger, severity: .warning, measured: largest, threshold: limit, reason: "folder")
          break
        }
      }
    }
    accept(signal, "growth", id, project: id)
    if let limit = root.diskLimit, let base = root.diskBaseline {
      let change = total - base
      accept(
        Signal(
          change >= limit ? .trigger : change < limit * 9 / 10 ? .recover : .hold,
          severity: .warning, measured: change, threshold: limit, reason: "project",
          recoverySeconds: 60, epoch: model.gap), "disk budget", id, project: id)
    }
  }
  func purge(_ id: String) {
    monitor?.flight.purge(id)
    growth[id] = nil
    engine.remove(scopeID: id)
    records.removeAll { $0.projectID == id || $0.scopeID == id }
    active = engine.active
    mark?.projects[id] = nil
    journal.write { try $0.purge(projectID: id) }
  }
  func checkpoint(_ model: Monitor) {
    let projects = model.states.filter { $0.value.available }.compactMapValues(\.total)
    let volumes = Dictionary(
      uniqueKeysWithValues: self.volumes.compactMap { entry in entry.bytes.map { (entry.id, $0) } })
    model.workers.checkpoint()
    let new = Mark(at: model.clock, projects: projects, volumes: volumes)
    mark = new
    model.range = .mark
    journal.write { try $0.save(new) }
    model.flight.append([HistoryEvent(.mark, at: new.at)], journal: journal)
  }
  func minute(_ model: Monitor) {
    let now = model.clock
    guard now.timeIntervalSince(lastPersist) >= 59 else { return }
    lastPersist = now
    if let mark, now.timeIntervalSince(mark.at) > 604800 {
      self.mark = nil
      if model.range == .mark { model.range = .recent }
    }
    for root in model.roots { evaluate(model, root: root) }
    engine.prune(at: now)
    var points = [Metric]()
    for (id, state) in model.states {
      if state.available, let total = state.total {
        points.append(
          Metric(scopeID: id, kind: "disk", at: now, value: total, epoch: model.gap, projectID: id))
      }
      if let last = state.memory.samples.last, now.timeIntervalSince(last.date) < 65 {
        points.append(
          Metric(
            scopeID: id, kind: "memory", at: now, value: last.bytes, epoch: model.gap, projectID: id
          ))
      }
    }
    for entry in volumes {
      if let bytes = entry.bytes {
        points.append(
          Metric(scopeID: entry.id, kind: "volume", at: now, value: bytes, epoch: model.gap))
      }
    }
    let maintenanceInterval: TimeInterval =
      model.platform.snapshot.reduceBackgroundWork && (usage ?? 0) < 48 << 20 ? 1800 : 900
    let maintain = now.timeIntervalSince(lastMaintain) > maintenanceInterval
    if maintain { lastMaintain = now }
    journal.write { [weak self, points] store in
      if maintain { try store.maintain(at: now) }
      try store.record(points)
      let usage = try store.diagnostics().totalBytes
      Task { @MainActor in self?.usage = usage }
    }
  }
  func end() {
    source?.cancel()
    source = nil
    pendingNotice?.cancel()
    journal.finish()
  }
}

extension Monitor {
  func showIncident(_ id: String) {
    safety.selected = id
    open(.incidents)
  }
  func chooseWorkspace() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.prompt = "Choose workspace"
    panel.begin { [weak self] response in
      guard let self, response == .OK, let url = panel.url else { return }
      Task {
        let candidates = await Task.detached(priority: .utility) {
          let fm = FileManager.default
          let children =
            (try? fm.contentsOfDirectory(
              at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
              options: .skipsHiddenFiles)) ?? []
          return children.filter { child in
            guard
              let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
              ), values.isDirectory == true, values.isSymbolicLink != true
            else { return false }
            return [
              ".git", "Package.swift", "package.json", "pyproject.toml", "Cargo.toml", "go.mod",
            ].contains { fm.fileExists(atPath: child.appendingPathComponent($0).path) }
          }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }.value
        if candidates.isEmpty {
          message = "No immediate project folders found. Use Add project to choose a folder."
        } else {
          safety.workspace = candidates
        }
      }
    }
  }
}

extension Safety {
  func interrupt() {
    lastPersist = .distantPast
    decisions = [:]
    level = nil
    mark?.coverage = .partial
    for item in active {
      accept(Signal(.missing), item.family, item.scopeID, project: item.projectID)
    }
  }
}

struct MarkButton: View {
  let model: Monitor
  var body: some View {
    Button {
      model.safety.checkpoint(model)
    } label: {
      Label("Mark now", systemImage: "flag")
    }.keyboardShortcut("m", modifiers: [.command, .shift]).help("Replace the current checkpoint")
  }
}
struct MarkSummary: View {
  let model: Monitor
  var body: some View {
    if model.range == .mark, let mark = model.safety.mark {
      let deltas = model.roots.compactMap(model.delta)
      VStack(alignment: .leading, spacing: 4) {
        HStack {
          Label("Since mark", systemImage: "flag").font(.headline)
          Spacer()
          Text("\(Measure.age(mark.at,now:model.clock)) ago")
        }
        Text(
          "\(Measure.bytes(deltas.isEmpty ? nil : deltas.reduce(0,+),signed:true)) on disk · \(model.safety.records.filter{$0.firstSeen >= mark.at}.count) incidents"
        ).foregroundStyle(.secondary)
        Text(
          "Peak memory \(Measure.bytes(model.workers.markPeak)) · \(model.workers.newCount) new workers still running"
        )
        if mark.coverage != .live || deltas.count < model.roots.count {
          Text("Partial coverage").foregroundStyle(.orange)
        }
      }.font(.callout)
    }
  }
}

struct WorkspaceSheet: View {
  let model: Monitor
  @State private var chosen = Set<URL>()
  var body: some View {
    VStack(alignment: .leading) {
      Text("Choose projects").font(.title2)
      List(model.safety.workspace, id: \.self, selection: $chosen) { url in
        Text(url.lastPathComponent).tag(url)
      }
      HStack {
        Button("Cancel") { model.safety.workspace = [] }
        Spacer()
        Button("Watch selected") {
          model.safety.workspace = []
          for url in chosen { model.add(url) }
        }.disabled(chosen.isEmpty).keyboardShortcut(.defaultAction)
      }
    }.padding().frame(width: 410, height: 360)
  }
}

struct WatchControls: View {
  let model: Monitor
  var body: some View {
    HStack {
      Button("Choose workspace…") { model.chooseWorkspace() }.buttonStyle(.plain).foregroundStyle(
        Color.current)
      Menu("Add shared folder") {
        ForEach(
          [
            ".cache", ".npm", ".ollama/models", ".codex", ".claude",
            "Library/Developer/Xcode/DerivedData",
          ], id: \.self
        ) { path in
          Button("~/" + path) {
            model.add(
              FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(path),
              shared: true)
          }
        }
        Divider()
        Button("Other shared folder…") { model.pick(shared: true) }
      }.menuStyle(.borderlessButton).fixedSize().help(
        "Folder names can be sensitive. Only choose folders you want to monitor.")
    }.disabled(model.demo)
  }
}
struct ProjectControls: View {
  let model: Monitor
  let root: Root
  @State private var exclusion = ""
  var body: some View {
    DisclosureGroup("Limits and exclusions") {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Picker(
            "Growth in 5 min",
            selection: Binding(
              get: { root.growthLimit ?? 2 << 30 }, set: { n in change { $0.growthLimit = n } })
          ) {
            ForEach([128, 512, 1024, 2048, 4096, 8192], id: \.self) { n in
              Text("\(n) MiB").tag(Int64(n) << 20)
            }
          }
          Picker(
            "Disk budget",
            selection: Binding(
              get: { root.diskLimit ?? 0 },
              set: { n in
                change {
                  $0.diskLimit = n > 0 ? n : nil
                  $0.diskBaseline = model.states[root.id]?.total
                }
              })
          ) {
            Text("Off").tag(Int64(0))
            ForEach([1, 2, 4, 8, 16, 32], id: \.self) { n in Text("\(n) GiB").tag(Int64(n) << 30) }
          }
          Button("Reset baseline") { change { $0.diskBaseline = model.states[root.id]?.total } }
            .disabled(model.states[root.id]?.available != true)
        }
        if !root.shared {
          Picker(
            "Memory budget",
            selection: Binding(
              get: { root.memoryLimit ?? 0 },
              set: { n in change { $0.memoryLimit = n > 0 ? n : nil } })
          ) {
            Text("Off").tag(Int64(0))
            ForEach(
              Array(Set([1, 2, 4, 8, 16, 32, Int(ProcessInfo.processInfo.physicalMemory >> 32)]))
                .sorted(), id: \.self
            ) { n in Text("\(n) GiB").tag(Int64(n) << 30) }
          }
        }
        Text("Disk budgets use the net growth of the entire project. They do not stop writes.")
          .foregroundStyle(.secondary)
        ForEach(root.exclusions, id: \.self) { path in
          HStack {
            Text(path)
            Spacer()
            Button("Include") {
              change {
                $0.exclusions.removeAll { $0 == path }
                $0.diskBaseline = nil
              }
            }
          }
        }
        HStack {
          TextField("Relative folder to exclude", text: $exclusion)
          Button("Exclude") {
            change {
              $0.exclusions.append(exclusion)
              $0.diskBaseline = nil
            }
            exclusion = ""
          }.disabled(
            exclusion.isEmpty || exclusion.hasPrefix("/")
              || exclusion.split(separator: "/").contains("..")
              || root.exclusions.contains(exclusion))
        }
      }.padding(.top, 8)
    }.panel().disabled(model.demo)
  }
  func change(_ apply: (inout Root) -> Void) {
    guard let i = model.roots.firstIndex(where: { $0.id == root.id }) else { return }
    apply(&model.roots[i])
    model.applyRoots()
  }
}
struct SafetySettings: View {
  @Bindable var model: Monitor
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      SettingsTitle(title: "Alerts", icon: "bell")
      SettingsRow(
        title: "macOS notifications", detail: "Show warnings when the Highwater window is closed."
      ) {
        Toggle(
          "Notifications",
          isOn: Binding(get: { model.safety.notifications }, set: { model.safety.enable($0) })
        ).labelsHidden()
      }
      Divider()
      SettingsRow(
        title: "High project CPU", detail: "Warn when a project averages 200% CPU for five minutes."
      ) {
        Toggle("CPU warnings", isOn: $model.workers.cpuAlerts).labelsHidden()
          .onChange(of: model.workers.cpuAlerts) {
            UserDefaults.standard.set(model.workers.cpuAlerts, forKey: "cpuAlerts")
          }
      }
      ForEach(model.safety.volumes, id: \.id) { entry in
        let reserve = Binding<Int>(
          get: { model.safety.reserves[entry.id] ?? 10 },
          set: {
            model.safety.reserves[entry.id] = $0
            UserDefaults.standard.set(model.safety.reserves, forKey: "reserves")
            model.lastVolume = nil
          })
        Divider()
        SettingsRow(
          title: entry.name + " reserve",
          detail: "Warn when available disk space falls below this amount."
        ) {
          HStack(spacing: 8) {
            Text("\(reserve.wrappedValue) GiB").fontWeight(.medium)
            Stepper("Reserve", value: reserve, in: 1...500).labelsHidden()
          }
        }
      }
    }.toggleStyle(.switch).controlSize(.small).frame(maxWidth: .infinity, alignment: .leading)
      .panel().disabled(model.demo)
  }
}

struct AlertCard: View {
  let model: Monitor
  let item: Incident
  var compact = false
  @Environment(\.dismiss) var dismiss
  var tint: Color { item.severity == .critical ? .red : .orange }
  var culprit: (Root, FolderDelta)? {
    guard item.family == "growth" || item.family == "volume" else { return nil }
    return model.roots.filter { item.projectID == nil || item.projectID == $0.id }.compactMap {
      root in
      model.folders(root).first.map { (root, $0) }
    }.filter { $0.1.bytes > 0 }.max { $0.1.bytes < $1.1.bytes }
  }
  var title: String {
    if item.family == "volume" {
      if !item.stale, item.isActive, let decision = model.safety.decisions[item.scopeID],
        let eta = decision.etaMinutes
      {
        return (eta == 1 ? "Under 1 min" : "About \(eta) min") + " until "
          + Measure.bytes(decision.reserveBytes) + " remains"
      }
      return "Low disk space · " + Measure.bytes(item.measured) + " available"
    }
    if item.family == DetectionRule.duplicate.rawValue {
      return "Possible duplicate service"
    }
    if item.family == "Memory trend" { return item.reason + " · " + Measure.bytes(item.measured) }
    if item.family == Transfers.family {
      return "Unusual upload · " + Measure.bytes(item.measured) + " sent in 5 min"
    }
    if item.family == "pressure" { return "Memory pressure · " + item.severity.rawValue }
    return item.family.capitalized
      + (item.family == "growth" || item.family == "disk budget"
        ? " · " + Measure.bytes(item.measured, signed: true) : "")
  }
  var detail: String {
    if item.stale || !item.isActive { return "Last observed " + item.lastSeen.formatted() }
    if item.family == DetectionRule.duplicate.rawValue,
      let project = item.projectID,
      let group = model.workers.snapshot?.duplicateServers.first(where: { $0.projectID == project })
    {
      let title = model.roots.first { $0.id == project }.map(model.title)
      return [title, group.name, servicePorts(group.ports)].compactMap { $0 }.joined(separator: " · ")
    }
    if let worker = model.workers.live.first(where: { $0.id.key == item.scopeID }) {
      return worker.name + " · PID " + String(worker.id.pid) + " · " + worker.explanation
    }
    if let (root, folder) = culprit {
      return model.title(root) + (folder.id.isEmpty ? "" : " › " + folder.id) + " · "
        + Measure.bytes(folder.bytes, signed: true) + " · " + model.range.rawValue
    }
    if item.family == "volume" { return "The loss is outside measured folders or unexplained." }
    return model.roots.first { $0.id == item.projectID }.map(model.title)
      ?? "Review the latest observations."
  }
  @Environment(\.colorScheme) var appearance
  var ink: Color {
    if appearance == .dark {
      return item.severity == .critical
        ? Color(red: 1, green: 0.52, blue: 0.55) : Color(red: 1, green: 0.77, blue: 0.41)
    }
    return item.severity == .critical
      ? Color(red: 0.77, green: 0.18, blue: 0.22) : Color(red: 0.64, green: 0.32, blue: 0.015)
  }
  var body: some View {
    HStack(alignment: compact ? .top : .center, spacing: compact ? 8 : 14) {
      Image(
        systemName: item.severity == .critical
          ? "exclamationmark.circle" : "exclamationmark.triangle"
      ).foregroundStyle(ink).font(.system(size: compact ? 16 : 21, weight: .medium))
      VStack(alignment: .leading, spacing: 6) {
        Text(title).foregroundStyle(ink).font(.system(size: compact ? 15 : 16, weight: .semibold))
        Text(
          !compact && item.family == "volume" && !item.stale && item.isActive
            ? Measure.bytes(item.measured) + " available · " + detail : detail
        ).lineLimit(2).truncationMode(.middle).help(detail)
        if (compact || model.page != .incidents), let agent = model.workers.agents.evidence[item.id] {
          Text("Observed · " + agent.name + " · PID " + String(agent.id.instance.pid) + " · " + agent.metric)
            .font(.callout).lineLimit(2).help(agent.detail)
        }
        if compact { actions.padding(.top, 4) }
      }
      if !compact {
        Spacer(minLength: 0)
        actions
      }
    }.frame(maxWidth: .infinity, alignment: .leading).padding(compact ? 14 : 16)
      .background(
        item.severity == .critical ? Color.criticalSurface : Color.warningSurface,
        in: RoundedRectangle(cornerRadius: 13)
      )
      .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(tint.opacity(0.28)))
  }
  var actions: some View {
    HStack(spacing: 8) {
      if compact { inspect }
      if let (root, folder) = culprit, compact || model.page == .incidents {
        Button {
          model.reveal(root, path: folder.id)
        } label: {
          Label(compact ? "Reveal" : "Reveal in Finder", systemImage: "folder")
        }.disabled(model.demo)
      } else if item.family == "volume" && culprit == nil {
        Button("Add folder") { model.pick() }.disabled(model.demo)
      }
      if item.isActive {
        snooze
      }
      if !compact && model.page != .incidents { inspect }
    }.buttonStyle(HWButton())
  }
  var snooze: some View {
    Menu {
      Button("15 minutes") { model.safety.snooze(item, seconds: 900) }
      Button("1 hour") { model.safety.snooze(item, seconds: 3600) }
      if item.reason == "run" {
        Button("Until run ends") {
          if let change = model.safety.engine.snooze(id: item.id, untilRunEnds: item.scopeID) {
            model.safety.save(change)
          }
        }
      }
    } label: {
      Text(
        (item.snoozedUntil ?? .distantPast) > model.clock || item.snoozedRunID != nil
          ? "Snoozed" : "Snooze"
      ).foregroundStyle(Color.primary)
    }
    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(.horizontal, 8)
    .frame(height: 28)
    .background(Color.control, in: RoundedRectangle(cornerRadius: 7)).overlay(
      RoundedRectangle(cornerRadius: 7).strokeBorder(Color.rule))
  }
  var inspect: some View {
    Button {
      if compact { dismiss() }
      if item.reason == "run" {
        model.sessions.selected = item.scopeID
        model.open(.sessions)
      } else {
        model.showIncident(item.id)
      }
    } label: {
      HStack {
        if !compact { Image(systemName: "arrow.right") }
        Text(item.family == DetectionRule.duplicate.rawValue ? "Compare services" : "View incident")
      }
    }.buttonStyle(HWButton(primary: true))
  }
}
struct IncidentList: View {
  let model: Monitor
  var body: some View {
    FlightTimeline(model: model)
  }
}
