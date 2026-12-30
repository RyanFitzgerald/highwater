import AppKit
import HighwaterCore
import Observation
import PlatformKit
import ProcessKit

struct PowerPoint: Identifiable {
  let date: Date
  var id: Date { date }
  let epoch: Int
  let seconds: Double
  let cpuPercent: Double?
  let memoryBytes: Int64?
  let battery: Int?
  let source: PlatformSnapshot.Power
  let charging: Bool?
  let thermal: ProcessInfo.ThermalState
  let lowPowerMode: Bool

  var thermalName: String {
    switch thermal {
    case .nominal: "Nominal"
    case .fair: "Fair"
    case .serious: "Serious"
    case .critical: "Critical"
    @unknown default: "Unavailable"
    }
  }
}

struct PowerInterval {
  let date: Date
  let seconds: Double
  let cpu: Double?
  let memory: Int64?
  let helpers: Int64?
  let background: Bool?
  let epoch: Int
  let appAndHelperCPU: Double?
}

struct PowerActivity: Identifiable {
  let id: String
  var name: String
  var points = [PowerInterval]()
  var writesPerSecond: Int64?
  var versions = [Int: String]()

  var currentVersion: String? { points.last.flatMap { versions[$0.epoch] } }

  // Compare consecutive known versions only. Gaps and incomplete app totals add no time.
  var versionComparison: String? {
    guard let version = currentVersion, versions.count > 1 else { return nil }
    var previous: String?
    var before = (cpu: 0.0, seconds: 0.0)
    var after = before
    for point in points.reversed() {
      guard let observed = versions[point.epoch] else { break }
      if observed != version && previous == nil { previous = observed }
      guard observed == (previous ?? version) else { break }
      guard let cpu = point.appAndHelperCPU, cpu.isFinite, cpu >= 0, point.seconds > 0 else { continue }
      if previous == nil {
        after.cpu += cpu * point.seconds
        after.seconds += point.seconds
      } else {
        before.cpu += cpu * point.seconds
        before.seconds += point.seconds
      }
    }
    guard let previous, before.seconds >= 60, after.seconds >= 60 else { return nil }
    return "App and helpers · Average CPU · v\(previous) \(appCPU(before.cpu / before.seconds))"
      + " (\(powerDuration(before.seconds))) → v\(version) \(appCPU(after.cpu / after.seconds))"
      + " (\(powerDuration(after.seconds)))"
  }
  var cpuTime: Double { points.reduce(0) { $0 + ($1.cpu ?? 0) * $1.seconds / 100 } }
  var measured: Double { points.reduce(0) { $0 + ($1.cpu == nil ? 0 : $1.seconds) } }
  var average: Double? { measured > 0 ? 100 * cpuTime / measured : nil }
  var peak: Double? { points.compactMap(\.cpu).max() }
  var background: Double { points.reduce(0) { $0 + ($1.background == true ? $1.seconds : 0) } }
  func trend(_ key: KeyPath<PowerInterval, Int64?>) -> [Reading] {
    var missing = 0
    return points.compactMap { point in
      guard let value = point[keyPath: key] else { missing += 1; return nil }
      return Reading(point.date, value, epoch: point.epoch + missing)
    }
  }
}

struct PowerEvent: Identifiable {
  let id = UUID()
  let date: Date
  let label: String
  var overlap: String?
}

@MainActor @Observable final class PowerModel {
  private(set) var history = [PowerPoint]()
  private(set) var activity = [String: PowerActivity]()
  private(set) var events = [PowerEvent]()
  private(set) var current: PlatformSnapshot?
  private(set) var graphics: GraphicsSnapshot?
  private(set) var checkingGraphics = false
  private(set) var inputIdleSeconds: Double?
  private var epoch = 0
  private var lastTick: (date: Date, uptime: Double, epoch: UInt64, complete: Bool)?
  private var lastWrites = [ProcessInstanceID: UInt64]()
  private var lastRoots = [String: ProcessInstanceID]()
  private var foreground: String?
  private var cleared: Date?
  private var lastGap: Int?
  @ObservationIgnored private var versionTask: Task<Void, Never>?
  private var checked = Set<ProcessInstanceID>()
  var memoryBytes: Int64? { current?.memoryBytes }
  var cpuPercent: Double? { current?.systemCPUPercent }

  func checkGraphics() async {
    guard current != nil, !checkingGraphics else { return }
    checkingGraphics = true
    defer { checkingGraphics = false }
    let generation = epoch
    let result = await Task.detached(priority: .utility) { GraphicsSnapshot.read() }.value
    guard !Task.isCancelled, epoch == generation else { return }
    graphics = result
  }

  func checkIdle() {
    inputIdleSeconds = PlatformSnapshot.sessionIdleSeconds()
  }

  func clear() {
    history.removeAll()
    activity.removeAll()
    events.removeAll()
    cleared = Date()
    resetBaseline()
  }

  private func resetBaseline() {
    epoch += 1
    lastTick = nil
    lastWrites.removeAll()
    lastRoots.removeAll()
    versionTask?.cancel()
    versionTask = nil
    checked.removeAll()
    foreground = nil
    current = nil
    graphics = nil
    inputIdleSeconds = nil
  }

  func interrupt(sleep: Bool, at date: Date = .now) {
    resetBaseline()
    event(sleep ? "Sleep" : "Wake", at: date)
  }

  private func event(_ label: String, at date: Date, overlap: String? = nil) {
    events.append(PowerEvent(date: date, label: label, overlap: overlap))
    if events.count > 64 { events.removeFirst() }
  }

  func tick(_ model: Monitor) {
    guard !model.demo, model.active else { return }
    if let lastGap, model.gap != lastGap { resetBaseline() }
    lastGap = model.gap
    let now = model.clock
    let cutoff = now.addingTimeInterval(-3600)
    if now < (history.last?.date ?? .distantPast).addingTimeInterval(-1) {
      clear()
      event("Clock changed", at: now)
    }
    if let date = current?.sampledAt, now.timeIntervalSince(date) > 45 { resetBaseline() }
    let data = model.platform.snapshot
    if let date = data.sampledAt, date != current?.sampledAt, date > (cleared ?? .distantPast),
       now.timeIntervalSince(date) <= 45, date > (history.last?.date ?? .distantPast) {
      let previous = history.last
      let elapsed = date.timeIntervalSince(previous?.date ?? date)
      let valid = previous?.epoch == epoch && data.interval.map { abs($0 - elapsed) < 1 } == true
      if !valid || (previous?.battery == nil) != (data.batteryPercent == nil) { epoch += 1 }
      let currentAssertions = current?.sleepAssertions
      current = data
      inputIdleSeconds = nil
      let point = PowerPoint(
        date: date, epoch: epoch, seconds: valid ? (data.interval ?? 0) : 0,
        cpuPercent: data.systemCPUPercent, memoryBytes: data.memoryBytes, battery: data.batteryPercent,
        source: data.power, charging: data.charging, thermal: data.thermalState,
        lowPowerMode: data.lowPowerMode)
      if valid, let previous {
        if previous.thermal != point.thermal || previous.battery != point.battery {
          let overlap = activity.values.compactMap { app -> (String, Double)? in
            let samples = app.points.suffix(12).filter { $0.date > previous.date && $0.date <= date }
            let cpu = samples.reduce(0) { $0 + ($1.cpu ?? 0) * $1.seconds }
            return cpu > 0 ? (app.name, cpu) : nil
          }.max { $0.1 < $1.1 }?.0
          if previous.thermal != point.thermal {
            event("Thermal state · " + point.thermalName, at: date, overlap: overlap)
          }
          if let before = previous.battery, let after = point.battery, before != after {
            event("Battery · \(before)% → \(after)%", at: date, overlap: overlap)
          }
        }
        if let old = currentAssertions, let new = data.sleepAssertions, old != new {
          event(new.isEmpty ? "Sleep assertions cleared" : "Sleep assertions · " + new.joined(separator: ", "),
                at: date)
        }
        if previous.source != point.source { event(point.source.rawValue, at: date) }
        if previous.lowPowerMode != point.lowPowerMode {
          event(point.lowPowerMode ? "Low Power Mode on" : "Low Power Mode off", at: date)
        }
      } else if previous != nil { event("Gap in power readings", at: date) }
      history.append(point)
      if history.count > 750 { history.removeFirst() }
    }
    history.removeAll { $0.date < cutoff }
    events.removeAll { $0.date < cutoff }
    guard let tick = model.workers.snapshot, tick.observedAt != lastTick?.date,
          tick.observedAt > (cleared ?? .distantPast), tick.observedAt >= cutoff else { return }
    record(model.workers.applications.apps, date: tick.observedAt, uptime: tick.uptime,
           censusComplete: tick.censusComplete,
           generation: tick.epoch, foregroundID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           writes: Dictionary(uniqueKeysWithValues: tick.processes.compactMap { worker in
             worker.diskBytesWritten.map { (worker.id, $0) }
           }))
    if !data.reduceBackgroundWork { checkVersions() }
  }

  private func checkVersions() {
    guard versionTask == nil else { return }
    checked.formIntersection(lastRoots.values)
    var pending = [(String, ProcessInstanceID, URL)]()
    for (id, root) in lastRoots where !checked.contains(root) {
      checked.insert(root)
      guard let app = NSRunningApplication(processIdentifier: root.pid), !app.isTerminated,
            app.bundleIdentifier == id, let url = app.bundleURL, url.isFileURL,
            NSRunningApplication.runningApplications(withBundleIdentifier: id).count == 1,
            let launched = app.launchDate,
            abs(launched.timeIntervalSince1970 - Double(root.startSeconds)) < 2 else { continue }
      pending.append((id, root, url))
      if pending.count >= 8 { break }
    }
    guard !pending.isEmpty else { return }
    versionTask = Task { [weak self, pending] in
      let versions = await Task.detached(priority: .utility) {
        pending.compactMap { id, root, url -> (String, ProcessInstanceID, String)? in
          // A replaced bundle can describe a newer version than the running process.
          let plist = url.appendingPathComponent("Contents/Info.plist")
          let started = Double(root.startSeconds) + Double(root.startMicroseconds) / 1e6
          guard let metadata = try? plist.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey]),
                let modified = metadata.contentModificationDate, modified.timeIntervalSince1970 <= started,
                let created = metadata.creationDate, created.timeIntervalSince1970 <= started,
                let info = CFBundleCopyInfoDictionaryForURL(url as CFURL) as? [String: Any],
                info["CFBundleIdentifier"] as? String == id,
                let version = info["CFBundleShortVersionString"] as? String,
                !version.isEmpty, version.utf8.count <= 32, version.first?.isNumber == true,
                version.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-+".contains($0)) })
          else { return nil }
          return (id, root, version)
        }
      }.value
      guard !Task.isCancelled, let self else { return }
      for (id, root, version) in versions where self.lastRoots[id] == root {
        if let segment = self.activity[id]?.points.last?.epoch {
          self.activity[id]?.versions[segment] = version
        }
      }
      self.versionTask = nil
    }
  }

  func record(_ apps: [AppUsage], date: Date, uptime: Double, censusComplete: Bool = true,
              generation: UInt64,
              foregroundID: String?, writes: [ProcessInstanceID: UInt64]) {
    let cutoff = date.addingTimeInterval(-3600)
    let elapsed = uptime - (lastTick?.uptime ?? uptime)
    let valid = generation == lastTick?.epoch && elapsed > 0 && elapsed <= 45
      && abs(date.timeIntervalSince(lastTick?.date ?? date) - elapsed) < 1
    let complete = censusComplete && lastTick?.complete == true
    var roots = [String: ProcessInstanceID]()
    for id in activity.keys {
      if (activity[id]?.points.last?.date ?? .distantPast) < cutoff { activity[id] = nil }
      else if (activity[id]?.points.first?.date ?? date) < cutoff {
        activity[id]?.points.removeAll { $0.date < cutoff }
      }
    }
    for app in apps.prefix(128) {
      guard let root = app.members.first(where: { $0.id.pid == app.pid })?.id else { continue }
      guard activity[app.id] != nil || activity.count < 192 else { continue }
      roots[app.id] = root
      let continuous = valid && lastRoots[app.id] == root && app.total.cpu != nil
      let background = foregroundID.flatMap { $0 == foreground ? $0 != app.id : nil }
      let helpers = app.members.filter { $0.id != root && $0.agent == nil && $0.terminal == nil }
      let helperBytes = ResourceTotal(helpers).bytes
      var series = activity.removeValue(forKey: app.id) ?? PowerActivity(id: app.id, name: app.name)
      series.name = app.name
      let segment = (series.points.last?.epoch ?? 0) + (continuous ? 0 : 1)
      if !continuous, lastRoots[app.id] == root, let version = series.currentVersion {
        series.versions[segment] = version
      }
      series.points.append(PowerInterval(
        date: date, seconds: continuous ? elapsed : 0, cpu: continuous ? app.total.cpu : nil,
        memory: app.total.bytes, helpers: helperBytes, background: background, epoch: segment,
        appAndHelperCPU: continuous && complete && !app.application.partial ? app.application.cpu : nil))
      if series.points.count > 750 { series.points.removeFirst() }
      if let first = series.points.first?.epoch, series.versions.keys.contains(where: { $0 < first }) {
        series.versions = series.versions.filter { $0.key >= first }
      }
      let writesDelta = app.members.compactMap { member -> Double? in
        guard let old = lastWrites[member.id], let new = writes[member.id], new >= old else { return nil }
        return Double(new - old)
      }
      series.writesPerSecond = continuous && !writesDelta.isEmpty
        ? Int64(exactly: (writesDelta.reduce(0, +) / elapsed).rounded()) : nil
      activity[app.id] = series
    }
    lastTick = (date, uptime, generation, censusComplete)
    foreground = foregroundID
    lastWrites = writes
    lastRoots = roots
  }

  private func observed(_ condition: (PowerPoint) -> Bool) -> Double {
    zip(history, history.dropFirst()).reduce(0) { total, pair in
      total + (condition(pair.0) && condition(pair.1) ? pair.1.seconds : 0)
    }
  }
  var batterySeconds: Double { observed { $0.source == .battery } }
  var chargingSeconds: Double { observed { $0.source == .ac && $0.charging == true } }

  func summary() -> [String: Any] {
    guard let current, let date = current.sampledAt, let last = history.last else {
      return ["available": false]
    }
    var result: [String: Any] = [
      "available": true, "sampledAt": date.ISO8601Format(), "powerSource": current.power.rawValue,
      "thermalState": last.thermalName, "lowPowerMode": current.lowPowerMode,
      "windowSeconds": 3600, "observedSeconds": observed { _ in true },
      "batterySeconds": batterySeconds, "chargingSeconds": chargingSeconds,
      "reducedSampling": current.reduceBackgroundWork
    ]
    result["sleepAssertionsAvailable"] = current.sleepAssertions != nil
    result["sleepAssertions"] = current.sleepAssertions
    // Do not send input timings, device names, app versions or process identifiers.
    result["inputIdleSampleAvailable"] = inputIdleSeconds != nil
    result["graphicsChecked"] = graphics != nil
    if let graphics {
      result["graphicsCheckedAt"] = graphics.sampledAt.ISO8601Format()
      result["graphicsCheckSeconds"] = graphics.elapsedSeconds
      result["metalDeviceCount"] = graphics.devices.count
      result["unifiedMemoryDeviceCount"] = graphics.devices.filter(\.unifiedMemory).count
    }
    result["batteryPercent"] = current.batteryPercent
    result["charging"] = current.charging
    result["systemCPUPercent"] = cpuPercent
    result["memoryUsedBytes"] = memoryBytes
    result["highwaterCPUPercent"] = current.cpuPercent
    result["highwaterFootprintBytes"] = current.footprintBytes
    result["highwaterBytesWritten"] = current.bytesWritten
    result["highwaterIdleWakeupsPerSecond"] = current.idleWakeupsPerSecond
    return result
  }
}
