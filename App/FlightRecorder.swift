import AppKit
import CryptoKit
import Foundation
import Observation
import ProcessKit
import SafetyKit

extension HistoryEvent {
  // The original incident key can include a PID. Only use this digest for local joins.
  static func token(_ key: String) -> UUID {
    let bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
    return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
  }

  var redacted: [String: Any] {
    var result: [String: Any] = [
      "eventID": id.uuidString, "observedAt": at.ISO8601Format(), "kind": kind.rawValue,
      "coverage": coverage.rawValue,
    ]
    result["subjectID"] = subject?.uuidString
    result["projectID"] = project?.uuidString
    result["family"] = family?.rawValue
    result["rule"] = detectionRule
    result["markedExpected"] = markedExpected
    result["startedAt"] = startedAt?.ISO8601Format()
    result["recoveredAt"] = recoveredAt?.ISO8601Format()
    result["durationSeconds"] = duration
    result["peakAt"] = peakAt?.ISO8601Format()
    if peakAt != nil { result["peakBytes"] = memoryBytes }
    result["memoryBytes"] = memoryBytes
    result["swapBytes"] = swapBytes
    result["availableBytes"] = availableBytes
    result["cpuPercent"] = cpuPercent
    result["changeBytes"] = changeBytes
    result["pressure"] = pressure.map { String(describing: $0) }
    result["workers"] = workers
    if !contributors.isEmpty {
      result["contributors"] = contributors.map { entry -> [String: Any] in
        var row: [String: Any] = [
          "id": entry.id.uuidString, "assignment": entry.assignment.rawValue, "bytes": entry.bytes,
          "since": entry.since.ISO8601Format(),
        ]
        row["projectID"] = entry.project?.uuidString
        row["changeBytes"] = entry.change
        row["cpuPercent"] = entry.cpuPercent
        return row
      }
    }
    return result
  }

  var isPoint: Bool { kind == .reading || kind == .summary || kind == .window }
  var isGap: Bool { kind == .gap || kind == .sleep }
}

struct FlightProcess {
  let id: ProcessInstanceID
  let executableID: String?
  let projectID: String?
  let runID: String?
  let evidence: OwnershipEvidence
  let footprintBytes: Int64?
  let cpuPercent: Double?
  let agent: Bool

  var significant: Bool { projectID != nil || agent || (footprintBytes ?? 0) >= 256 << 20 }
}

@MainActor @Observable final class FlightRecorder {
  private(set) var history = [HistoryEvent]()
  private(set) var generation = 0
  var showAway = false
  var hasReturnSummary = false
  private(set) var processDetailLimited = false
  private var incompleteCensus: HistoryEvent?
  var awaySince: Date?
  var awayEnd: Date?
  private var absent: Date?
  private var sleeping: Date?
  private var interrupted: Date?
  private var writeGap: Date?
  @ObservationIgnored private var deferredDetail = [HistoryEvent]()
  private var lastSaved = Date.distantPast
  private var summary = Date.distantPast
  private var lastProcess: Date?
  private var continuity = SampleContinuity()
  private var rolling = [HistoryEvent]()
  private var sizes = [UUID: (UUID?, Int64)]()
  private var previous = [ProcessInstanceID: Track]()
  // ProcessKit waits for a second complete census before confirming an exit.
  private var missing = [ProcessInstanceID: Track]()
  private var runs = [String: Int]()
  private var contributors = [Contributor]()
  private var lastPressure: PressureLevel?

  private struct Track {
    let id: UUID
    let image: String?
    let project: UUID?
    let first: Date
    let evidence: OwnershipEvidence
    let run: String?
    var samples = [(uptime: TimeInterval, date: Date, bytes: Int64)]()
    var bytes: Int64?
  }

  var absenceMinutes: Int {
    UserDefaults.standard.object(forKey: "awayMinutes") as? Int ?? 60
  }

  func events() -> [[String: Any]] { events(limit: history.count) }
  func events(limit: Int) -> [[String: Any]] {
    history.prefix(max(0, limit)).map(\.redacted)
  }

  func restore(_ events: [HistoryEvent], journal: Journal) {
    let known = Set(history.map(\.id))
    history += events.filter { !known.contains($0.id) }
    history.sort { $0.at > $1.at }
    if let last = events.first?.at {
      let now = Date()
      var gap = HistoryEvent(.gap, at: now, coverage: .partial)
      gap.startedAt = last
      append([gap], journal: journal)
    }
  }

  func clear() {
    generation += 1
    deferredDetail.removeAll()
    history = []
    absent = nil
    awaySince = nil
    awayEnd = nil
    showAway = false
    hasReturnSummary = false
    sleeping = nil
    interrupted = nil
    writeGap = nil
    runs = [:]
    resetSample()
  }

  func purge(_ id: String) {
    guard let owner = UUID(uuidString: id) else { return }
    generation += 1
    deferredDetail.removeAll { $0.project == owner }
    history.removeAll { $0.project == owner }
    for i in history.indices where history[i].contributors.contains(where: { $0.project == owner })
    {
      history[i].removeContributors(for: owner)
    }
    resetSample()
  }

  private func resetSample() {
    rolling = []
    sizes = [:]
    previous = [:]
    missing = [:]
    contributors = []
    lastProcess = nil
    lastPressure = nil
    lastSaved = .distantPast
    summary = .distantPast
    continuity = SampleContinuity()
    incompleteCensus = nil
    processDetailLimited = false
  }

  func interrupt(sleep: Bool) {
    if sleep {
      sleeping = Date()
      if absent == nil { absent = sleeping }
    }
    interrupted = interrupted ?? rolling.last?.at ?? Date()
    resetSample()
  }

  func append(_ batch: [HistoryEvent], journal: Journal) {
    guard !batch.isEmpty else { return }
    var additions = batch
    if let writeGap {
      var gap = HistoryEvent(.gap, at: Date(), coverage: .partial)
      gap.startedAt = writeGap
      additions.append(gap)
      self.writeGap = nil
    }
    let ids = Set(additions.map(\.id))
    history.removeAll { ids.contains($0.id) }
    history.insert(contentsOf: additions.sorted { $0.at > $1.at }, at: 0)
    if additions.contains(where: {
      $0.at < (history.dropFirst(additions.count).first?.at ?? .distantPast)
    }) {
      history.sort { $0.at > $1.at }
    }
    if history.count > 5000 {
      var detail = 0
      history.removeAll { event in
        guard [.processObserved, .exitObserved, .footprint].contains(event.kind) else {
          return false
        }
        detail += 1
        return detail > 1024
      }
      if history.count > 5000 {
        var retained = 0
        history.removeAll { event in
          if event.kind == .alert, event.recoveredAt == nil { return false }
          retained += 1
          return retained > 5000
        }
      }
    }
    // Keep live events visible immediately. Write routine process changes with the
    // next minute sample or earlier if an incident, mark, or lifecycle event arrives.
    deferredDetail.append(contentsOf: additions)
    if deferredDetail.count >= 128 || additions.contains(where: {
      ![.processObserved, .exitObserved, .footprint].contains($0.kind)
    }) {
      flush(journal)
    }
  }

  func flush(_ journal: Journal) {
    guard !deferredDetail.isEmpty else { return }
    let additions = deferredDetail
    deferredDetail.removeAll()
    let version = generation
    journal.write { [weak self, additions] store in
      do {
        for start in stride(from: 0, to: additions.count, by: 128) {
          try store.recordEvents(Array(additions[start...].prefix(128)))
        }
      } catch {
        Task { @MainActor in
          guard let self, version == self.generation else { return }
          self.writeGap = additions.compactMap { $0.isGap ? $0.startedAt : $0.at }.min() ?? Date()
        }
        throw error
      }
    }
  }

  func observe(_ item: Incident, journal: Journal) {
    guard item.severity != .none, item.state != .pending else { return }
    let id = HistoryEvent.token(item.id)
    let known = history.first { $0.id == id }
    guard known == nil || known?.recoveredAt != item.resolvedAt else { return }
    var event =
      known
      ?? HistoryEvent(
        .alert, at: item.firstSeen, id: id,
        project: item.projectID.flatMap(UUID.init(uuidString:)), coverage: .partial)
    event.startedAt = item.firstSeen
    event.recoveredAt = item.resolvedAt
    event.detectionRule = DetectionRule(rawValue: item.family)?.rawValue
    if item.markedExpected { event.markedExpected = true }
    switch item.family.lowercased() {
    case "pressure": event.family = .pressure
    case "volume": event.family = .volume
    case let name where name.contains("cpu"): event.family = .cpu
    case let name where name.contains("worker"): event.family = .workers
    case let name where name.contains("memory"): event.family = .memory
    case let name where name.contains("disk") || name == "growth": event.family = .disk
    case let name where name.contains("upload"): event.family = .upload
    default: event.family = .other
    }
    var batch = [HistoryEvent]()
    if known == nil {
      let window = rolling.filter { item.firstSeen.timeIntervalSince($0.at) <= 300 }
      batch += window.map { point in
        var copy = point
        copy.kind = .window
        return copy
      }
      if let last = window.last, abs(last.at.timeIntervalSince(item.firstSeen)) <= 20 {
        assignPeak(last, to: &event)
      }
    }
    if let end = item.resolvedAt {
      var recovery = HistoryEvent(
        .recovery, at: end, project: event.project, subject: event.id,
        coverage: event.coverage)
      recovery.family = event.family
      recovery.detectionRule = event.detectionRule
      recovery.markedExpected = event.markedExpected
      recovery.startedAt = event.startedAt
      recovery.recoveredAt = end
      recovery.peakAt = event.peakAt
      recovery.memoryBytes = event.memoryBytes
      recovery.swapBytes = event.swapBytes
      batch.append(recovery)
    }
    batch.append(event)
    append(batch, journal: journal)
  }

  private func assignPeak(_ point: HistoryEvent, to event: inout HistoryEvent) {
    event.peakAt = point.at
    event.memoryBytes = point.memoryBytes
    event.swapBytes = point.swapBytes
    event.cpuPercent = point.cpuPercent
    event.availableBytes = point.availableBytes
    event.pressure = point.pressure
    event.contributors = point.contributors
  }

  func tick(_ model: Monitor) {
    let now = model.clock
    let journal = model.safety.journal
    var batch = [HistoryEvent]()
    if let start = sleeping ?? interrupted {
      var gap = HistoryEvent(sleeping == nil ? .gap : .sleep, at: now, coverage: .partial)
      gap.startedAt = start
      batch.append(gap)
      interrupted = nil
      sleeping = nil
    }
    updateAbsence(model)
    if let snapshot = model.workers.snapshot, snapshot.observedAt != lastProcess {
      let agents = Set(model.workers.agents.live.flatMap { $0.session.members.map(\.id) })
      let processes = snapshot.processes.prefix(4096).map { worker in
        FlightProcess(
          id: worker.id, executableID: worker.executableID, projectID: worker.projectID,
          runID: worker.runID, evidence: worker.evidence, footprintBytes: worker.footprintBytes,
          cpuPercent: worker.cpuPercent, agent: agents.contains(worker.id))
      }
      batch += sampleProcesses(
        processes, exits: snapshot.confirmedExits, at: snapshot.observedAt,
        uptime: snapshot.uptime, epoch: snapshot.epoch, complete: snapshot.censusComplete,
        truncated: snapshot.processes.count > 4096)
    }
    let fresh = lastProcess.map { abs(now.timeIntervalSince($0)) <= 20 } == true
    let complete = fresh && model.workers.snapshot?.censusComplete == true && !processDetailLimited
    var point = HistoryEvent(.reading, at: now, coverage: complete ? .live : .partial)
    point.memoryBytes = model.power.memoryBytes
    point.cpuPercent = model.power.cpuPercent
    point.swapBytes = fresh ? model.workers.snapshot?.swapUsedBytes : nil
    point.availableBytes = model.capacity
    point.pressure = model.safety.level
    point.contributors = fresh ? contributors : []
    if let previous = rolling.last {
      if let old = previous.availableBytes, let free = point.availableBytes, old - free >= 64 << 20
      {
        var loss = HistoryEvent(.volumeLoss, at: now)
        loss.changeBytes = free - old
        loss.availableBytes = free
        batch.append(loss)
      }
      if let old = previous.swapBytes, let swap = point.swapBytes, abs(swap - old) >= 64 << 20 {
        var event = HistoryEvent(.swap, at: now)
        event.swapBytes = swap
        event.changeBytes = swap - old
        batch.append(event)
      }
    }
    if point.pressure != lastPressure {
      var event = HistoryEvent(.pressure, at: now)
      event.pressure = point.pressure
      event.memoryBytes = point.memoryBytes
      batch.append(event)
      lastPressure = point.pressure
    }
    for (key, state) in model.states {
      guard let project = UUID(uuidString: key) else { continue }
      guard state.available, let bytes = state.total else {
        sizes[project] = nil
        continue
      }
      if let (epoch, old) = sizes[project], epoch == state.epoch, abs(bytes - old) >= 16 << 20 {
        var event = HistoryEvent(.projectGrowth, at: now, project: project)
        event.changeBytes = bytes - old
        batch.append(event)
      } else if sizes[project]?.0 == state.epoch, sizes[project] != nil {
        continue
      }
      sizes[project] = (state.epoch, bytes)
    }
    sampleRuns(model, into: &batch)
    if !fresh && lastProcess != nil {
      var gap = HistoryEvent(.gap, at: now, coverage: .partial)
      gap.startedAt = lastProcess
      batch.append(gap)
      resetSample()
    }
    rolling.removeAll { now.timeIntervalSince($0.at) > 300 }
    if rolling.count >= 64 { rolling.removeFirst() }
    rolling.append(point)
    var inWindow = false
    for item in model.safety.active where !item.stale {
      let id = HistoryEvent.token(item.id)
      guard var event = history.first(where: { $0.id == id }) else { continue }
      if now.timeIntervalSince(item.firstSeen) <= 300 { inWindow = true }
      if let bytes = point.memoryBytes, bytes > (event.memoryBytes ?? -1) {
        assignPeak(point, to: &event)
        batch.append(event)
      }
    }
    if inWindow || processDetailLimited || now.timeIntervalSince(lastSaved) >= 59 {
      if inWindow {
        point.kind = .window
      } else if now.timeIntervalSince(summary) >= 899 {
        point.kind = .summary
        summary = now
      } else {
        point.contributors = []
      }
      batch.append(point)
      lastSaved = now
      history.removeAll { $0.expires <= now }
    }
    append(batch, journal: journal)
  }

  private func sampleRuns(_ model: Monitor, into batch: inout [HistoryEvent]) {
    var next = [String: Int]()
    for run in model.sessions.rows {
      let count = run.endedAt == nil ? -1 : run.survivors.count
      next[run.id] = count
      guard runs[run.id] != count else { continue }
      let owner = UUID(uuidString: run.projectID)
      let key = HistoryEvent.token(run.id)
      if runs[run.id] == nil {
        batch.append(HistoryEvent(.runStarted, at: run.startedAt, project: owner, subject: key))
      }
      if let end = run.endedAt {
        if (runs[run.id] ?? -1) == -1 {
          var event = HistoryEvent(
            .runEnded, at: end, project: owner, subject: key,
            coverage: run.partial ? .partial : .live)
          event.startedAt = run.startedAt
          event.memoryBytes = run.peakMemoryBytes
          event.changeBytes = run.diskDeltaBytes
          batch.append(event)
        }
        if count > 0 || (runs[run.id] ?? -1) > 0 {
          var event = HistoryEvent(.remainingWorkers, at: model.clock, project: owner, subject: key)
          event.workers = count
          event.memoryBytes = run.survivorBytes
          batch.append(event)
        }
      }
    }
    runs = next
  }

  func sampleProcesses(
    _ processes: [FlightProcess], exits: [ProcessInstanceID], at now: Date,
    uptime: Double, epoch: UInt64, complete: Bool, truncated: Bool = false
  ) -> [HistoryEvent] {
    var batch = [HistoryEvent]()
    let previousCensus = lastProcess != nil && incompleteCensus == nil
    let discontinuity = continuity.observe(
      at: now, uptime: uptime, epoch: epoch, complete: complete)
    if !complete || discontinuity != nil {
      if incompleteCensus == nil {
        var gap = HistoryEvent(.gap, at: now, coverage: .partial)
        gap.startedAt = discontinuity ?? now
        batch.append(gap)
        if !complete { incompleteCensus = gap }
      }
      previous = [:]
      missing = [:]
      rolling = []
      sizes = [:]
    } else if var gap = incompleteCensus {
      gap.at = now
      batch.append(gap)
      incompleteCensus = nil
    }
    lastProcess = now
    var next = [ProcessInstanceID: Track]()
    var leaders = [Contributor]()
    var changes = [HistoryEvent]()
    for id in exits {
      guard let track = missing[id] ?? previous[id] else { continue }
      var event = HistoryEvent(.exitObserved, at: now, project: track.project, subject: track.id)
      event.startedAt = track.first
      event.memoryBytes = track.bytes
      changes.append(event)
    }
    for worker in processes where worker.significant {
      let owner = worker.projectID.flatMap(UUID.init(uuidString:))
      let prior = previous[worker.id]
      let stable =
        prior?.image == worker.executableID && prior?.project == owner
        && prior?.evidence == worker.evidence && prior?.run == worker.runID
      let old = stable ? prior : nil
      let value = worker.footprintBytes
      var track =
        old
        ?? Track(
          id: UUID(), image: worker.executableID, project: owner,
          first: now, evidence: worker.evidence, run: worker.runID, bytes: nil)
      let change =
        worker.executableID == nil ? nil : value.flatMap { bytes in old?.bytes.map { bytes - $0 } }
      if previousCensus, discontinuity == nil, complete,
        prior == nil || abs(change ?? 0) >= 128 << 20
      {
        var event = HistoryEvent(
          prior == nil ? .processObserved : .footprint, at: now,
          project: owner, subject: track.id, coverage: .partial)
        event.changeBytes = change
        event.memoryBytes = value
        changes.append(event)
      }
      track.bytes = value
      guard let value, value > 0, worker.executableID != nil else {
        track.samples = []
        next[worker.id] = track
        continue
      }
      track.samples.removeAll { uptime - $0.uptime > 300 }
      if uptime - (track.samples.last?.uptime ?? -.infinity) >= 29 {
        track.samples.append((uptime, now, value))
      }
      next[worker.id] = track
      let assignment: Contributor.Assignment =
        worker.agent
        ? .agent : Contributor.Assignment(rawValue: worker.evidence.rawValue) ?? .unassigned
      let delta = track.samples.first.flatMap { $0.date == now ? nil : value - $0.bytes }
      leaders.append(
        Contributor(
          id: track.id, project: owner, assignment: assignment, bytes: value,
          change: delta, cpuPercent: worker.cpuPercent, since: track.samples.first?.date ?? now))
    }
    missing = complete ? previous.filter { next[$0.key] == nil } : [:]
    previous = complete ? next : [:]
    contributors = Array(
      leaders.sorted {
        (max(0, $0.change ?? 0), $0.bytes) > (max(0, $1.change ?? 0), $1.bytes)
      }.prefix(5))
    batch += changes.prefix(32)
    processDetailLimited = changes.count > 32 || truncated
    return batch
  }

  private func updateAbsence(_ model: Monitor) {
    guard !model.benchmark, !model.demo else { return }
    // Query elapsed idle time only. No keyboard, pointer or application data is captured.
    let inputs: [CGEventType] = [
      .keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel,
    ]
    let idle =
      inputs.map {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
      }.min() ?? 0
    observeAbsence(at: model.clock, idle: idle, minutes: absenceMinutes)
  }

  func observeAbsence(at now: Date, idle: Double, minutes: Int) {
    guard minutes > 0 else {
      absent = nil
      hasReturnSummary = false
      return
    }
    let minimum = Double(minutes) * 60
    if idle.isFinite, idle >= minimum {
      if absent == nil { absent = now.addingTimeInterval(-min(idle, 7 * 86400)) }
    } else if let start = absent {
      absent = nil
      if now.timeIntervalSince(start) >= minimum {
        awaySince = start
        awayEnd = now
        hasReturnSummary = true
      }
    }
  }
}
