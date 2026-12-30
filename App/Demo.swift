import AppKit
import HighwaterCore
import InvestigationKit
import SafetyKit
import SwiftUI

enum Scenario: String, CaseIterable {
  case overview = "Healthy"
  case recovered = "Recovered pressure"
  case disk = "Growing log"
  case memory = "Rising worker"
  case survivors = "Leftover workers"
  case overlap = "Concurrent sessions"
  case unexplained = "Unexplained loss"
  case critical = "Critical space"
}
extension Monitor {
  func replay(_ scenario: Scenario) {
    guard demo else { return }
    self.scenario = scenario
    flight.clear()
    safety = Safety()
    safety.notifications = false
    safety.reserves = [:]
    states = [:]
    roots = []
    selection = nil
    page = .overview
    range = .recent
    clock = Calendar.current.date(
      bySettingHour: scenario == .recovered ? 10 : 9,
      minute: scenario == .recovered ? 0 : scenario == .overview ? 41 : 46, second: 0,
      of: Date(timeIntervalSince1970: 1_798_414_800))!
    let end = clock
    let danger = scenario == .critical
    let loss = scenario == .disk || danger || scenario == .unexplained
    let mark = end.addingTimeInterval(-1920)
    var initial = [String: Int64]()
    volume = Series()
    pressure = "Normal"
    workers = Workers()
    workers.markPeak = 7_301_444_403
    workers.peak = workers.markPeak
    for n in 0...32 {
      let date = mark.addingTimeInterval(Double(n) * 60)
      workers.memory.record(
        Int64(
          ([3.4, 3.6, 3.5, 3.8, 3.9, 4.5, 4.4, 4.7, 4.8, 4.7, 5.8, 6.4, 6.3, 6.8, 5.8, 6.0, 5.86][
            n / 2]) * 1_073_741_824), at: date)
      workers.cpu.record(
        Int64(
          [
            1700, 2000, 3600, 2400, 2800, 3700, 2900, 3000, 3200, 5300, 3700, 6910, 5200, 4600,
            2700, 4300, 4200,
          ][n / 2]), at: date)
    }
    var rule = VolumeRule()
    for minute in 0...32 {
      let date = mark.addingTimeInterval(Double(minute) * 60)
      let n = Double(max(0, minute - 27))
      let value =
        (scenario == .overview
          ? Int64(
            [426, 414, 408, 384, 382, 301, 293, 224, 211, 215, 204, 149, 45, 38, 15, 12, 0][
              minute / 2]) << 20 : danger ? Int64(max(0, 27 - minute)) * (6 << 30) / 27 : 0)
        + Int64(((danger ? 28.0 : 34.0) - (loss ? n * 1.2 : 0)) * 1_073_741_824)
      let result = rule.observe(availableBytes: value, at: Double(minute) * 60, epoch: 1)
      volume.record(value, at: date)
      capacity = value
      safety.decisions["sample"] = result
      safety.accept(result.signal, "volume", "sample", now: date, uptime: Double(minute) * 60)
    }
    safety.volumes = [
      Capacity(
        id: "sample", name: "Macintosh HD", bytes: capacity, home: true, totalBytes: 512 << 30)
    ]
    safety.available["sample"] = volume
    for (j, name) in ["atlas-web", "studio-api", "mobile-ios", "design-kit", "Shared caches"]
      .enumerated()
    {
      let root = Root(id: "demo" + String(j), path: "/Demo/" + name, shared: j == 4)
      roots.append(root)
      var state = ProjectState()
      let base = Int64(6 - j) << 30
      initial[root.id] = base
      var change = Int64([318, 96, 24, 12, -32][j]) << 20
      if scenario == .disk { change = Int64([6144, 24, 0, 8, -32][j]) << 20 }
      if danger && j == 0 { change = 13_207_024_435 }
      if scenario == .unexplained { change = 0 }
      for n in 0...32 {
        let date = mark.addingTimeInterval(Double(n) * 60)
        let portion = Double(max(0, n - 27)) / 5
        state.total = base + Int64(Double(change) * portion)
        state.history.record(state.total!, at: date)
        if j < 4 {
          let baseline = [3.1, 1.4, 0.859375, 0.5][j]
          let levels = [
            [0.51, 0.54, 0.76, 0.79, 0.84, 1.07, 1.19, 0.96, 0.94, 1.0],
            [0.42, 0.56, 0.56, 0.69, 0.89, 0.94, 0.82, 1.21, 1.03, 1.0],
            [0.23, 0.27, 0.32, 0.43, 0.61, 0.52, 0.59, 0.89, 0.98, 1.0],
          ]
          let level = j < 3 ? levels[j][n * 9 / 32] : 1.0
          var memory = baseline * (level + (n == 32 ? 0 : sin(Double(n * 17 + j)) * 0.023))
          if scenario == .memory && j == 0 { memory = 0.6 + Double(max(0, n - 22)) * 0.25 }
          state.currentMemory = Int64(memory * 1_073_741_824)
          state.memory.record(state.currentMemory!, at: date)
        }
      }
      state.cpu = [24, 10, 7, 1, nil][j]
      state.workers = [8, 5, 4, 2, nil][j]
      state.changes = [
        FolderDelta(
          id: [".next/logs", "dist", "build", "DerivedData", "npm"][j],
          date: end.addingTimeInterval(-10), bytes: change,
          direct: Int64([6554, 86, 300, 2150, 1229][j]) << 20)
      ]
      state.health = "Live"
      state.updated = end
      states[root.id] = state
    }
    sampleWorkers = [
      InvestigationWorker(
        id: "one", name: "node", pid: 28410,
        memoryBytes: scenario == .memory ? 3_328_599_655 : 1_932_735_283,
        evidence: scenario == .memory ? .directory : .descendant, ageSeconds: 2460,
        initialBytes: 644_245_094),
      InvestigationWorker(
        id: "two", name: "esbuild", pid: 28437, memoryBytes: 512 << 20, evidence: .descendant,
        ageSeconds: 2340),
    ]
    if scenario == .memory || scenario == .survivors {
      safety.accept(
        Signal(
          .trigger, severity: .warning, measured: scenario == .memory ? 3_328_599_655 : 2,
          reason: "Possible memory leak"),
        scenario == .memory ? "Memory trend" : "2 workers still running", "one", project: "demo0",
        now: end)
    }
    safety.mark = Mark(
      at: mark, projects: initial,
      volumes: ["sample": (34 << 30) + (scenario == .overview ? 426 << 20 : 0)])
    if scenario == .overview || danger { range = .mark }
    if scenario == .overlap || scenario == .survivors || scenario == .memory {
      selection = "demo0"
      page = .projects
    }
    workers.applications = .sampleData(projects: roots)
    workers.agents = .demo(workers.applications.sessions, at: end)
    sessions = Sessions()
    for index in 1...3 {
      var record = SessionRecord(
        id: "demo-run-\(index)", project: index == 1 ? "demo1" : "demo0",
        start: end.addingTimeInterval(-2940),
        end: (scenario == .survivors ? index == 3 : index == 1)
          ? end.addingTimeInterval(-120) : nil,
        peak: 4_509_715_660, disk: 13_207_024_435, count: 12, overlap: index == 1 ? 0 : 1,
        partial: false, label: index == 2 ? "Claude" : "Codex")
      if scenario == .recovered && index == 1 { record.end = end.addingTimeInterval(-480) }
      sessions.archive.insert(record, at: 0)
      for n in 0...49 {
        let v =
          n > 47
          ? 2.3
          : min(
            4.2,
            0.15 + Double(n) * 0.096 + 0.24 * sin(Double(n) * 0.93) - Double(max(0, n - 38)) * 0.15)
        sessions.series[record.id, default: Series()].record(
          Int64(v * 1_073_741_824), at: record.start.addingTimeInterval(Double(n) * 60))
      }
    }
    if scenario == .recovered { replayReturn(at: end, since: mark) }
    if scenario == .disk || scenario == .unexplained { page = .incidents }
    if scenario == .survivors || scenario == .overlap {
      selection = nil
      page = .sessions
      sessions.selected = "demo-run-3"
    }
  }

  private func replayReturn(at end: Date, since mark: Date) {
    range = .mark
    let peak = end.addingTimeInterval(-18 * 60)
    let recovery = peak.addingTimeInterval(240)
    let run = HistoryEvent.token("demo-run-1")
    let workspace = HistoryEvent.token("demo1")
    safety.accept(
      Signal(.trigger, severity: .warning), "pressure", "system", now: peak, uptime: 600)
    safety.accept(Signal(.recover), "pressure", "system", now: recovery, uptime: 840)
    guard let item = safety.records.first(where: { $0.family == "pressure" }) else { return }
    var alert = HistoryEvent(.alert, at: peak, id: HistoryEvent.token(item.id))
    alert.family = .pressure
    alert.startedAt = peak
    alert.peakAt = peak
    alert.memoryBytes = 43_700_000_000
    alert.swapBytes = 2 << 30
    alert.pressure = .warning
    alert.recoveredAt = recovery
    alert.contributors = [
      Contributor(
        id: UUID(), project: workspace, assignment: .registered, bytes: 4_509_715_660,
        change: 2_800_000_000, cpuPercent: 130, since: mark)
    ]
    var recovered = HistoryEvent(.recovery, at: recovery, subject: alert.id)
    recovered.family = .pressure
    var workersLeft = HistoryEvent(
      .remainingWorkers, at: end.addingTimeInterval(-360), project: workspace, subject: run)
    workersLeft.workers = 2
    var events = [
      alert, recovered, workersLeft,
      HistoryEvent(.runEnded, at: end.addingTimeInterval(-480), project: workspace, subject: run),
    ]
    for minute in 0...32 {
      let time = mark.addingTimeInterval(Double(minute * 60))
      var point = HistoryEvent(.reading, at: time)
      let fraction = max(0, 1 - abs(time.timeIntervalSince(peak)) / 360)
      point.memoryBytes = 23_700_000_000 + Int64(fraction * 20_000_000_000)
      point.pressure = (peak..<recovery).contains(time) ? .warning : .normal
      point.availableBytes = capacity
      point.cpuPercent = 34 + fraction * 40
      if time == peak { point.contributors = alert.contributors }
      events.append(point)
    }
    flight.append(events, journal: safety.journal)
    flight.awaySince = mark
    flight.awayEnd = end
    flight.hasReturnSummary = true
  }
}
