import Foundation
import HighwaterCore
import RunKit
import SafetyKit

/// All decisions and changes are serialized by the app's main actor.
struct ResourcePlan {
  struct Claim: Identifiable {
    let id: String
    let owner: String
    let run: String?
    let task: String
    let workers: Int
    let memory: Int64
    let disk: Int64
    let initialMemory: Int64?
    let initialDisk: Int64?
    let expires: TimeInterval
  }

  struct Load {
    var freeMemory: Int64?
    var freeDisk: Int64?
    var stale = false
    var critical = false
    var busy = false
    var pressureKnown = true
    var liveMemory: [String: Int64] = [:]
    var diskGrowth: [String: Int64] = [:]
  }
  struct Advice {
    let count: Int
    let reasons: [String]
    let status: String
  }

  var limit = max(1, ProcessInfo.processInfo.activeProcessorCount - 1)
  private(set) var claims: [Claim] = []
  var used: Int { claims.reduce(0) { $0 + $1.workers } }

  mutating func prune(at now: TimeInterval, keeping valid: (Claim) -> Bool) {
    claims.removeAll { $0.expires <= now || !valid($0) }
  }
  mutating func release(_ id: String, owner: String) -> Bool {
    guard let index = claims.firstIndex(where: { $0.id == id && $0.owner == owner }) else {
      return false
    }
    claims.remove(at: index)
    return true
  }

  func advise(_ request: AgentRequest, load: Load) -> Advice {
    guard !load.stale, var memory = load.freeMemory, var disk = load.freeDisk else {
      return Advice(count: 0, reasons: ["Missing or stale measurements"], status: "unknown")
    }
    var reasons = [String]()
    var slots = limit
    for claim in claims {
      slots -= claim.workers
      let owned = claim.run.flatMap { load.liveMemory[$0] }
      let growth = claim.run.flatMap { load.diskGrowth[$0] }
      let consumed = max(0, (owned ?? 0) - (claim.initialMemory ?? owned ?? 0))
      let allocated = max(0, (growth ?? 0) - (claim.initialDisk ?? growth ?? 0))
      if (claim.memory > 0 && (owned == nil || claim.initialMemory == nil))
        || (claim.disk > 0 && (growth == nil || claim.initialDisk == nil))
      {
        if !reasons.contains("Reservation use unknown") {
          reasons.append("Reservation use unknown")
        }
      }
      memory = max(0, memory - max(0, claim.memory - consumed))
      disk = max(0, disk - max(0, claim.disk - allocated))
    }
    let requested = request.workers ?? limit
    var count = max(0, min(requested, slots))
    if !load.pressureKnown {
      reasons.append("Pressure unknown")
      count = min(1, count)
    }
    if requested > slots { reasons.append("Worker limit") }
    if load.critical {
      count = 0
      reasons.append("Critical pressure or temperature")
    }
    if disk <= (request.diskBytes ?? 0) {
      count = 0
      reasons.append("Disk reserve")
    }
    if memory <= (request.memoryBytes ?? 0) {
      count = 0
      reasons.append("Memory headroom")
    }
    if load.busy && count > 1 {
      count = 1
      reasons.append("Elevated load")
    }
    return Advice(
      count: count, reasons: reasons,
      status: count == 0
        ? "wait" : count < requested || !reasons.isEmpty ? "constrained" : "available")
  }

  mutating func reserve(
    _ request: AgentRequest, owner: String, run: String?, at now: TimeInterval, load: Load
  ) -> Claim? {
    guard request.valid, request.tool == .reserve, let workers = request.workers else { return nil }
    let prior = claims.first { $0.id == request.reservationID }
    if request.reservationID != nil {
      guard let prior, prior.owner == owner, prior.run == run, prior.expires > now else {
        return nil
      }
    } else if let run, claims.contains(where: { $0.run == run }) {
      // A second claim for one run would credit the same live usage twice.
      return nil
    }
    let memory = request.memoryBytes ?? prior?.memory ?? 0
    let disk = request.diskBytes ?? prior?.disk ?? 0
    let extra = max(0, workers - (prior?.workers ?? 0))
    let extraMemory = max(0, memory - (prior?.memory ?? 0))
    let extraDisk = max(0, disk - (prior?.disk ?? 0))
    if extra > 0 || extraMemory > 0 || extraDisk > 0 {
      let increase = AgentRequest(
        tool: .preflight, workers: max(1, extra),
        memoryBytes: extraMemory, diskBytes: extraDisk)
      var snapshot = self
      if extra == 0 { snapshot.limit += 1 }
      guard snapshot.advise(increase, load: load).count == max(1, extra) else { return nil }
    }
    let id = request.reservationID ?? UUID().uuidString
    claims.removeAll { $0.id == id }
    let claim = Claim(
      id: id, owner: owner, run: run, task: request.task ?? prior?.task ?? "other",
      workers: workers, memory: memory, disk: disk,
      initialMemory: prior?.initialMemory ?? run.flatMap { load.liveMemory[$0] },
      initialDisk: prior?.initialDisk ?? run.flatMap { load.diskGrowth[$0] },
      expires: now + Double(request.ttlSeconds ?? 120))
    claims.append(claim)
    return claim
  }
}

/// Cursors describe positions in a bounded feed. They confer no authority.
struct AgentEvents {
  private var buffer = [(key: String, data: [String: Any])]()
  private var base = UUID().uuidString
  private var previous = [UUID: HistoryEvent]()
  private var previousSlots: Int?
  private var lastPorts: Set<UInt16>?
  private var lastObservation: Date?

  mutating func observePorts(_ ports: Set<UInt16>?, at date: Date) {
    guard let ports else {
      if lastPorts != nil {
        buffer.append(
          (
            UUID().uuidString,
            [
              "kind": "ports", "coverage": "partial",
              "observedAt": date.ISO8601Format(),
            ]
          ))
      }
      lastPorts = nil
      return
    }
    defer { lastPorts = ports }
    guard let old = lastPorts, old != ports else { return }
    let added = ports.subtracting(old)
    let absent = old.subtracting(ports)
    buffer.append(
      (
        UUID().uuidString,
        [
          "kind": "ports", "observedAt": date.ISO8601Format(),
          "newlyObserved": Array(added.sorted().prefix(32)),
          "noLongerObserved": Array(absent.sorted().prefix(32)),
          "truncated": added.count > 32 || absent.count > 32,
        ]
      ))
  }
  mutating func update(_ rows: [HistoryEvent], slots: Int, at date: Date) {
    if let lastObservation,
      date.timeIntervalSince(lastObservation) > 60
        || (rows.count >= 128 && !previous.isEmpty
          && !rows.contains(where: { previous[$0.id] != nil }))
    {
      // Invalidate old cursors if the producer outran the retained window.
      base = UUID().uuidString
      buffer.removeAll()
      previous.removeAll()
      previousSlots = nil
    }
    lastObservation = date
    var seen = [UUID: HistoryEvent]()
    for row in rows.prefix(128).reversed() {
      seen[row.id] = row
      guard previous[row.id] != row else { continue }
      buffer.append((UUID().uuidString, row.redacted))
    }
    previous = seen
    if previousSlots != slots {
      buffer.append(
        (
          UUID().uuidString,
          [
            "kind": "capacity", "availableWorkerSlots": slots,
            "observedAt": date.ISO8601Format(),
          ]
        ))
      previousSlots = slots
    }
    if buffer.count > 256 {
      base = buffer[buffer.count - 257].key
      buffer.removeFirst(buffer.count - 256)
    }
  }
  func read(_ cursor: String?, limit: Int) -> [String: Any] {
    let start = cursor.flatMap { id in
      id == base ? 0 : buffer.firstIndex { $0.key == id }.map { $0 + 1 }
    }
    let offset = start ?? max(0, buffer.count - limit)
    var slice = buffer.dropFirst(offset).prefix(limit)
    while slice.count > 1,
      (try? JSONSerialization.data(withJSONObject: slice.map(\.data)).count) ?? 12000 > 11000
    {
      slice = slice.dropLast()
    }
    return [
      "rows": slice.map(\.data), "nextCursor": slice.last?.key ?? cursorForEnd,
      "gap": cursor != nil && start == nil, "hasMore": offset + slice.count < buffer.count,
      "pollAfterSeconds": 5,
    ]
  }
  private var cursorForEnd: String { buffer.last?.key ?? base }
}

extension Monitor {
  var currentLoad: ResourcePlan.Load {
    let home = safety.volumes.first(where: { $0.home })
    let reserve = home.flatMap { safety.decisions[$0.id]?.reserveBytes }
    let memory = power.memoryBytes.map {
      max(0, Int64(ProcessInfo.processInfo.physicalMemory) - $0)
    }
    let disk = capacity.flatMap { bytes in reserve.map { max(0, bytes - $0) } }
    let age = Date().timeIntervalSince(workers.last ?? .distantPast)
    let volumeAge = Date().timeIntervalSince(lastVolume ?? .distantPast)
    let thermal = platform.snapshot.thermalState
    let platformAge = Date().timeIntervalSince(platform.snapshot.sampledAt ?? .distantPast)
    let critical = safety.level == .critical || thermal == .critical
    let busy =
      safety.level == .warning || thermal == .serious || (power.cpuPercent ?? 0) > 85
      || agentAccess.swapRising
    var load = ResourcePlan.Load(
      freeMemory: memory, freeDisk: disk,
      stale: !(0...30).contains(age)
        || !(0...75).contains(volumeAge) || workers.snapshot == nil
        || !(0...40).contains(platformAge) || power.cpuPercent == nil,
      critical: critical, busy: busy, pressureKnown: safety.level != nil)
    for session in sessions.rows where session.state == .running && !session.partial {
      load.liveMemory[session.id] = session.memoryBytes
      if session.overlaps.isEmpty {
        load.diskGrowth[session.id] = session.diskDeltaBytes.map { max(0, $0) }
      }
    }
    return load
  }
}
