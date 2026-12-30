import Charts
import Foundation
import HighwaterCore
import ProcessKit
import SafetyKit
import SwiftUI

extension ProcessInstanceID {
  var key: String { "\(sessionID.uuidString)-\(pid)-\(startSeconds)-\(startMicroseconds)" }
}
extension ProcessSample {
  var explanation: String {
    switch evidence {
    case .registered: "Registered session root"
    case .descendant: "Observed child of a registered session"
    case .manual: "Assigned by you for this process only"
    case .directory: "Working directory inside the project"
    case .likely: "Likely owner from the parent process"
    case .ambiguous: "Conflicting project evidence"
    case .shared: "Shared launcher"
    case .unassigned: "No project evidence"
    }
  }
}

@Observable @MainActor final class Workers {
  let collector = ProcessMonitor()
  var snapshot: ProcessSnapshot?
  var agents = AgentActivity()
  var applications = ApplicationUsage()
  var appSelection: String?
  var inspected: ProcessTarget?
  var tickCost: Double?
  var cpuAlerts = UserDefaults.standard.bool(forKey: "cpuAlerts")
  var memory = Series()
  var cpu = Series()
  var peak: Int64?
  var atMark = Set<ProcessInstanceID>()
  var markPeak: Int64?
  var last: Date?
  var detailStarted: Date?
  var sampling = false
  var live: [ProcessSample] { snapshot?.processes ?? [] }
  var owned: [ProcessSample] { live.filter { $0.projectID != nil } }
  var memoryTotal: Int64? {
    let values = snapshot?.projects.compactMap(\.footprintBytes) ?? []
    return values.isEmpty ? nil : values.reduce(0, +)
  }
  var cpuTotal: Double? {
    let values = snapshot?.projects.compactMap(\.cpuPercent) ?? []
    return values.isEmpty ? nil : values.reduce(0, +)
  }
  var newCount: Int { owned.filter { !atMark.contains($0.id) }.count }
  func checkpoint() {
    atMark = Set(live.prefix(2048).map(\.id))
    markPeak = memoryTotal
  }
  func gap() {
    agents.gap()
    snapshot = nil
    detailStarted = nil
    applications = ApplicationUsage()
    last = nil
    Task { await collector.resetContinuity() }
  }
  func sample(_ model: Monitor, force: Bool = false) async {
    let now = Date()
    let inspecting =
      model.page == .sessions && model.window?.isVisible == true && !agents.live.isEmpty
    let platform = model.platform.snapshot
    let backoff = platform.thermalState == .serious || platform.thermalState == .critical
    let conserve =
      model.window?.isVisible != true
      && (platform.onBattery == true || ProcessInfo.processInfo.isLowPowerModeEnabled)
    let burst = detailStarted.map { (0..<60).contains(now.timeIntervalSince($0)) } ?? false
    let detailed = inspecting || burst || model.sessions.tracker.hasActiveRuns
    let interval: TimeInterval = backoff || conserve ? 9 : detailed ? 4 : 9
    guard !model.demo, model.active, !sampling,
      force
        || now.timeIntervalSince(last ?? .distantPast)
          >= interval
    else { return }
    sampling = true
    defer { sampling = false }
    let generation = model.gap
    let roots = model.roots
    let projects = roots.filter { !$0.shared }.map {
      ProcessProject(id: $0.id, path: $0.path, memoryBudgetBytes: $0.memoryLimit)
    }
    let started = ProcessInfo.processInfo.systemUptime
    let tick = await collector.sample(
      projects: projects, registrations: model.sessions.registrations(collector.sessionID),
      cpuAlerts: cpuAlerts)
    let apps = RunningApps.roots()
    let usage = await Task.detached(priority: .utility) {
      ApplicationUsage(samples: tick.processes, roots: apps)
    }.value
    tickCost = ProcessInfo.processInfo.systemUptime - started
    guard generation == model.gap, model.active, !model.demo, roots == model.roots else { return }
    await model.transfers.update(tick, applications: usage, model: model)
    guard generation == model.gap, model.active, model.workers === self, roots == model.roots else {
      return
    }
    await model.sessions.sample(tick, model: model)
    guard generation == model.gap, model.active, model.workers === self, roots == model.roots else {
      return
    }
    applications = usage
    snapshot = tick
    last = now
    if let value = memoryTotal {
      peak = max(peak ?? 0, value)
      if model.safety.mark != nil { markPeak = max(markPeak ?? 0, value) }
      memory.record(value, at: now, epoch: generation)
    }
    if let value = cpuTotal { cpu.record(Int64(value * 100), at: now, epoch: generation) }
    let counts = Dictionary(grouping: owned, by: { $0.projectID! }).mapValues(\.count)
    for project in tick.projects {
      let id = project.projectID
      var state = model.states[id] ?? ProjectState()
      state.cpu = project.cpuPercent
      state.workers = counts[id] ?? 0
      state.currentMemory = project.footprintBytes
      if let value = project.footprintBytes {
        state.memory.record(value, at: now, epoch: generation)
      } else {
        state.currentMemory = nil
      }
      model.states[id] = state
      let valid = project.coverage == .live
      func evaluate(
        _ name: String, _ fired: Bool, _ value: Int64?, _ limit: Int64?, _ delay: Double = 0
      ) {
        let signal = Signal(
          fired ? .trigger : valid ? .recover : .missing, severity: .warning, measured: value,
          threshold: limit, recoverySeconds: delay, epoch: generation)
        model.safety.accept(signal, name, id, project: id)
      }
      evaluate("Worker burst", project.workerBurst, Int64(project.newWorkerCount), 30, 10)
      evaluate("High CPU", project.highCPU, project.cpuFiveMinutePercent.map(Int64.init), 200, 10)
      let limit = roots.first { $0.id == id }?.memoryLimit
      let budget = project.budgetEligibleBytes
      if let limit, let budget, budget >= limit * 9 / 10, !project.budgetExceeded {
        model.safety.accept(Signal(.hold), "Memory budget", id, project: id)
      } else {
        evaluate("Memory budget", project.budgetExceeded, budget, limit, 60)
      }
    }
    if tick.processes.contains(where: { $0.possibleLeak || $0.fastGrowth }) {
      if detailStarted == nil { detailStarted = now }
    } else if tick.censusComplete {
      detailStarted = nil
    }
    for sample in tick.processes {
      let firing = sample.possibleLeak || sample.fastGrowth
      guard firing || model.safety.active.contains(where: { $0.scopeID == sample.id.key }) else {
        continue
      }
      let signal = Signal(
        firing ? .trigger : sample.coverage == .live ? .recover : .missing, severity: .warning,
        measured: sample.footprintBytes, threshold: 2 << 30,
        reason: sample.possibleLeak ? "Possible memory leak" : "Fast memory growth",
        recoverySeconds: 180, epoch: generation)
      model.safety.accept(signal, "Memory trend", sample.id.key, project: sample.projectID)
    }
    for id in tick.confirmedExits { model.safety.accept(Signal(.recover), "Memory trend", id.key) }
    agents.observe(usage, tick: tick, alerts: model.safety.active)
  }
}

func percent(_ n: Double?) -> String { n.map { String(format: "%.0f%%", $0) } ?? "—" }

struct MemoryGraph: View {
  let model: Monitor
  var body: some View {
    let roots = Array(
      model.roots.filter { !$0.shared }.sorted {
        (model.states[$0.id]?.currentMemory ?? -1) > (model.states[$1.id]?.currentMemory ?? -1)
      }.prefix(3))
    let start =
      model.range == .mark
      ? (model.safety.mark?.at ?? model.clock)
      : model.clock.addingTimeInterval(-(model.range.seconds ?? 300))
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Memory by project").font(.system(size: 14, weight: .semibold))
        Spacer()
        ForEach(roots) { root in
          HStack(spacing: 5) {
            Circle().fill(model.tint(root)).frame(width: 8, height: 8)
            Text(model.title(root)).font(.system(size: 12)).foregroundStyle(Color.muted).lineLimit(
              1
            ).truncationMode(.middle)
          }
        }
      }
      if roots.contains(where: { (model.states[$0.id]?.memory.samples.count ?? 0) > 1 }) {
        Chart {
          ForEach(roots) { root in
            let tint = model.tint(root)
            let points = (model.states[root.id]?.memory.samples ?? []).filter { $0.date >= start }
            ForEach(points) { point in
              let key = root.id + String(point.epoch)
              let y = Double(point.bytes) / 1_073_741_824
              AreaMark(
                x: .value("Time", point.date), y: .value("GiB", y), series: .value("Project", key),
                stacking: .unstacked
              ).interpolationMethod(.monotone)
                .foregroundStyle(
                  LinearGradient(
                    colors: [tint.opacity(0.23), tint.opacity(0.015)], startPoint: .top,
                    endPoint: .bottom))
              LineMark(
                x: .value("Time", point.date), y: .value("GiB", y), series: .value("Project", key)
              ).interpolationMethod(.monotone).foregroundStyle(tint).lineStyle(
                StrokeStyle(lineWidth: 1.7))
              if point.date == points.last?.date {
                PointMark(x: .value("Time", point.date), y: .value("GiB", y)).foregroundStyle(tint)
                  .symbolSize(36)
              }
            }
          }
        }.chartLegend(.hidden).chartXScale(range: .plotDimension(padding: 5))
          .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) {
              AxisValueLabel(format: .dateTime.hour().minute())
            }
          }
          .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 5)) { value in
              AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
              AxisValueLabel {
                if let gib = value.as(Double.self) {
                  Text(gib == 0 ? "0" : gib.formatted() + " GiB")
                }
              }
            }
          }.frame(
            height: model.safety.top == nil ? 143 : 113)
      } else {
        Text("Waiting for project memory samples.").foregroundStyle(.secondary).frame(height: 90)
      }
    }.panel()
  }
}
