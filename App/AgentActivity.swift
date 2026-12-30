import Foundation
import HighwaterCore
import ProcessKit
import SafetyKit

// A process can replace its executable without changing its PID or launch time.
struct AgentKey: Hashable, Sendable {
  let instance: ProcessInstanceID
  let image: String?
}

struct AgentCounter: Sendable {
  let image: String?
  let written: UInt64?
}

struct AgentReading: Identifiable, Sendable {
  let session: AgentSessionUsage
  let at: Date
  let memory: [Reading]
  let cpuHundredths: [Reading]
  let writes: [Reading]
  let rates: [ProcessInstanceID: Int64]
  let partial: Bool

  var id: AgentKey { AgentKey(instance: session.id, image: session.executableID) }
  var pid: String { String(session.id.pid) }
  var projects: Set<String> { Set(session.members.compactMap(\.project)) }
  var change: Int64? {
    guard memory.count >= 2, let first = memory.first, let last = memory.last else { return nil }
    return last.bytes - first.bytes
  }
  var writeRate: Int64? { rate(for: session.members) }
  func rate(for members: [AppMember]) -> Int64? {
    let values = members.compactMap { rates[$0.id] }
    guard !values.isEmpty else { return nil }
    return values.reduce(0) { min(Int64.max - $1, $0) + $1 }
  }
}

// Keep the observation that accompanied the alert even if its process later exits.
// Never persist it, send it to MCP or use it to authorize a process action.
struct AgentEvidence: Identifiable {
  let id: AgentKey
  let name: String
  let host: String
  let observedAt: Date
  let metric: String
  let detail: String
}

struct AgentActivity {
  private(set) var live = [AgentReading]()
  private(set) var evidence = [String: AgentEvidence]()
  private var counters = [ProcessInstanceID: AgentCounter]()
  private var sampledAlerts = Set<String>()
  private var epoch: UInt64?
  private var lastUptime: TimeInterval?
  private var previousOwners = [ProcessInstanceID: AgentKey]()

  mutating func gap() {
    live = []
    counters = [:]
    previousOwners = [:]
    epoch = nil
    lastUptime = nil
  }

  mutating func update(
    _ sessions: [AgentSessionUsage], counters next: [ProcessInstanceID: AgentCounter],
    at date: Date, uptime: TimeInterval, epoch: UInt64, complete: Bool
  ) {
    let elapsed = uptime - (lastUptime ?? uptime)
    if self.epoch != epoch || elapsed <= 0 || elapsed > 25 { gap() }
    let prior = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0) })
    var owners = [ProcessInstanceID: AgentKey]()
    var readings = [AgentReading]()
    for session in sessions {
      let key = AgentKey(instance: session.id, image: session.executableID)
      let previous = prior[key]

      var rates = [ProcessInstanceID: Int64]()
      var reset = false
      for member in session.members {
        owners[member.id] = key
        guard let previous else { continue }
        // An old worker newly linked to this launch is a change in attribution.
        guard previousOwners[member.id] == key else {
          if Double(member.id.startSeconds) < previous.at.timeIntervalSince1970.rounded(.down) {
            reset = true
          }
          continue
        }
        guard let current = next[member.id], let old = counters[member.id],
          let image = current.image, image == old.image
        else {
          reset = true
          continue
        }
        guard let start = old.written, let end = current.written, end >= start else { continue }
        let rate = Double(end - start) / elapsed
        if rate < Double(Int64.max) { rates[member.id] = Int64(rate.rounded()) }
      }
      func history(_ old: [Reading]?, _ value: Int64?) -> [Reading] {
        guard let value else { return [] }
        var points = reset || session.executableID == nil ? [] : old ?? []
        points.removeAll { date <= $0.date || date.timeIntervalSince($0.date) > 300 }
        if points.count >= 80 { points.removeFirst() }
        points.append(Reading(date, value))
        return points
      }
      let memory = session.members.contains { $0.bytes == nil } ? nil : session.total.bytes
      let cpu = session.members.contains { $0.cpu == nil } ? nil : session.total.cpu
      let writes =
        rates.count == session.members.count
        ? rates.values.reduce(Int64(0)) { min(Int64.max - $1, $0) + $1 } : nil
      readings.append(
        AgentReading(
          session: session, at: date, memory: history(previous?.memory, memory),
          cpuHundredths: history(
            previous?.cpuHundredths, cpu.flatMap { Int64(exactly: ($0 * 100).rounded()) }),
          writes: history(previous?.writes, writes), rates: rates,
          partial: !complete || session.total.partial || rates.count < session.members.count))
    }
    live = readings
    counters = next
    previousOwners = owners
    self.epoch = epoch
    lastUptime = uptime
  }

  mutating func observe(_ usage: ApplicationUsage, tick: ProcessSnapshot, alerts: [Incident]) {
    let ids = Set(usage.sessions.flatMap { $0.members.map(\.id) })
    var values = [ProcessInstanceID: AgentCounter]()
    for row in tick.processes where ids.contains(row.id) {
      values[row.id] = AgentCounter(image: row.executableID, written: row.diskBytesWritten)
    }
    update(
      usage.sessions, counters: values, at: tick.observedAt, uptime: tick.uptime,
      epoch: tick.epoch, complete: tick.censusComplete)
    capture(alerts, at: tick.observedAt)
  }

  mutating func capture(_ alerts: [Incident], at date: Date) {
    // Only associate the first sample. A later writer can be unrelated to the alert.
    defer { sampledAlerts = Set(alerts.map(\.id)) }
    for item in alerts
    where !item.stale && item.state == .open && !sampledAlerts.contains(item.id)
      && evidence[item.id] == nil
      && abs(date.timeIntervalSince(item.firstSeen)) < 30
    {
      if let match = match(item) { evidence[item.id] = match }
    }
    if evidence.count > 64 {
      for entry in evidence.sorted(by: { $0.value.observedAt > $1.value.observedAt }).dropFirst(64)
      {
        evidence[entry.key] = nil
      }
    }
  }

  private func match(_ item: Incident) -> AgentEvidence? {
    var best: (Double, AgentEvidence)?
    for row in live {
      let members = row.session.members.filter {
        item.projectID == nil || $0.project == item.projectID
      }
      guard !members.isEmpty else { continue }
      let total = ResourceTotal(members)
      let value: Double
      let metric: String
      let detail: String
      switch item.family {
      case "Memory trend":
        guard let worker = members.first(where: { $0.id.key == item.scopeID }) else { continue }
        value = 1
        metric = worker.name + " · PID " + String(worker.id.pid)
        detail = "The process in this alert was part of this agent session."
      case "High CPU":
        guard let cpu = total.cpu, cpu > 0 else { continue }
        value = cpu
        metric = appCPU(cpu) + " CPU"
        detail = "Highest sampled CPU among agents in this project when the alert opened."
      case "pressure", "Memory budget":
        guard let bytes = total.bytes, bytes > 0 else { continue }
        value = Double(bytes)
        metric = appBytes(bytes) + " memory"
        detail =
          "Largest observed agent footprint in the affected scope. Other processes can contribute."
      case "growth", "disk budget", "volume":
        guard let rate = row.rate(for: members), rate > 0 else { continue }
        value = Double(rate)
        metric = Measure.bytes(rate) + "/s written"
        detail =
          "Highest observed agent write rate. Writes can overwrite data or go to another location."
      case "Worker burst":
        let count = members.filter {
          $0.id.startSeconds > 0
            && abs(Double($0.id.startSeconds) - row.at.timeIntervalSince1970) <= 60
        }.count
        guard count > 0 else { continue }
        value = Double(count)
        metric = "\(count) started in 1 min"
        detail = "Most newly started processes among agents in this project."
      default: continue
      }
      if value > (best?.0 ?? 0) {
        best = (
          value,
          AgentEvidence(
            id: row.id, name: row.session.name, host: row.session.host,
            observedAt: row.at, metric: metric, detail: detail)
        )
      }
    }
    return best?.1
  }
}

extension AgentActivity {
  static func demo(_ sessions: [AgentSessionUsage], at now: Date) -> Self {
    var activity = Self()
    activity.live = sessions.enumerated().map { index, session in
      let size = session.total.bytes ?? 0
      let growth = Int64([312, 84, -23][index % 3]) * 1_000_000
      let history = (0...30).map { step in
        let date = now.addingTimeInterval(Double(step - 30) * 10)
        let value = size - growth * Int64(30 - step) / 30
        return Reading(date, value - Int64(step % 5) * 4_000_000)
      }
      let rates = Dictionary(
        uniqueKeysWithValues: session.members.map {
          ($0.id, Int64(index == 0 ? 1_048_576 : 12_288))
        })
      let cpu = Int64((session.total.cpu ?? 0) * 100)
      let writes = rates.values.reduce(0, +)
      let cpuHistory = history.enumerated().map { offset, point in
        Reading(point.date, cpu + Int64(offset % 6) * 300)
      }
      let writeHistory = history.enumerated().map { offset, point in
        Reading(point.date, offset % 3 == 0 ? writes : writes / 4)
      }
      return AgentReading(
        session: session, at: now, memory: history, cpuHundredths: cpuHistory,
        writes: writeHistory, rates: rates, partial: false)
    }
    return activity
  }
}
