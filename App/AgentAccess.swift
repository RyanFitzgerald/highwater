import AppKit
import HighwaterCore
import ProcessKit
import RunKit
import SafetyKit
import SwiftUI

// App and agent labels require separate consent. Worker handles are local to this app instance.
// Never serialize Monitor, a file URL, a process name, or a raw error for the agent.
@MainActor @Observable final class AgentAccess {
  enum Mode: String, CaseIterable {
    case off = "Off"
    case read = "Read only"
    case review = "Review requests"
  }
  struct Proposal: Identifiable {
    let id: UUID
    let request: AgentRequest
    let created = ProcessInfo.processInfo.systemUptime
    var expired: Bool { ProcessInfo.processInfo.systemUptime - created > 300 }
  }
  struct Target: Hashable {
    let identity: RunIdentity
    let run: String
    let project: String
  }
  var handles = [Target: String]()
  var shareApps = false
  private(set) var mode = Mode.off
  private(set) var pending: Proposal?
  var waiting = [Proposal]()
  private(set) var lastAccess: Date?
  private var expiry: Task<Void, Never>?
  private typealias Object = [String: Any]

  func configure(_ value: Mode, save: Bool) {
    invalidateAuthority()
    mode = value
    handles.removeAll()
    if value == .off {
      shareApps = false
      shareTraffic = false
    }
    discard()
    if mode == .off { lastAccess = nil }
    if save { UserDefaults.standard.set(value.rawValue, forKey: "agentMode") }
  }

  @ObservationIgnored var auditURL: URL?
  @ObservationIgnored let auditWriter = DispatchQueue(label: "Highwater.audit", qos: .utility)
  @ObservationIgnored var auditDirty = false
  @ObservationIgnored var lastFlush = Date.distantPast
  @ObservationIgnored var lastCensus: Date?
  var shareTraffic = false {
    didSet { if oldValue != shareTraffic { feed = AgentEvents() } }
  }
  var plan = ResourcePlan()
  var grants = [String: Grant]()
  var log = [LogEntry]()
  var receipts = [UUID: Receipt]()
  var feed = AgentEvents()
  var swapRising = false
  var priorSwap: (Date, Int64)?
  var accessGeneration = UUID()
  var processIDs = [ProcessInstanceID: String]()

  func discard(_ status: String = "declined") {
    if let pending { complete(pending.id, status) }
    dismiss()
  }

  private func dismiss() {
    expiry?.cancel()
    expiry = nil
    pending = nil
    while !waiting.isEmpty {
      let next = waiting.removeFirst()
      if next.expired {
        complete(next.id, "expired")
        continue
      }
      present(next)
      break
    }
  }

  private func present(_ proposal: Proposal) {
    pending = proposal
    let delay = max(0, proposal.created + 300 - ProcessInfo.processInfo.systemUptime)
    expiry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      if self?.pending?.id == proposal.id { self?.discard("expired") }
    }
  }

  private func target(_ request: AgentRequest, model: Monitor) -> Target? {
    guard let handle = request.worker,
      let key = handles.first(where: { $0.value == handle })?.key, key.project == request.project,
      let run = model.sessions.rows.first(where: { $0.id == key.run && $0.projectID == key.project }
      ),
      run.workers.contains(where: { $0.identity == key.identity && $0.canStop })
    else { return nil }
    return key
  }
  func stopDescription(_ request: AgentRequest, model: Monitor) -> String {
    guard let key = target(request, model: model),
      let worker = model.sessions.rows.first(where: { $0.id == key.run })?.workers.first(where: {
        $0.identity == key.identity
      })
    else {
      return "This worker is no longer eligible."
    }
    return
      "Review a stop request for \(worker.name) (PID \(worker.identity.pid)). You must confirm again before Highwater sends a stop request."
  }

  func approve(_ id: UUID, model: Monitor) {
    guard mode == .review, model.active, !model.demo, !model.benchmark,
      let proposal = pending, proposal.id == id
    else { return }
    dismiss()
    guard !proposal.expired else {
      complete(id, "expired")
      return
    }
    complete(id, "approved")
    apply(proposal, model: model, trusted: false)
  }

  private func apply(_ proposal: Proposal, model: Monitor, trusted: Bool) {
    let request = proposal.request
    let id = proposal.id
    if request.tool != .propose {
      performOperation(proposal, model: model)
      return
    }
    guard let action = request.action else {
      complete(id, "failed")
      return
    }
    var outcome = "failed"
    defer { complete(id, outcome) }
    switch action {
    case .stop:
      guard let key = target(proposal.request, model: model) else {
        model.message = "The requested worker is no longer eligible."
        return
      }
      handles[key] = nil
      if trusted {
        guard key.run == request.verifiedRunID,
          let ticket = model.sessions.tracker.prepareStop(key.identity), !ticket.isRoot,
          ticket.runID == key.run
        else { return }
        outcome = "checking"
        let epoch = accessGeneration
        Task { [weak self, weak model] in
          guard let self, let model, epoch == self.accessGeneration,
            self.allowed(request, model: model, workerRun: key.run)
          else {
            self?.complete(id, "revoked")
            return
          }
          let result = await model.sessions.tracker.stop(ticket)
          self.complete(id, result.rawValue)
        }
      } else {
        guard model.sessions.review == nil else { return }
        model.sessions.reviewWorker(key.identity, model: model)
        if model.sessions.review?.identity == key.identity {
          model.sessions.review?.requestID = id
          outcome = "reviewOpened"
        }
      }
    case .watch:
      model.pick()
      outcome = "pickerOpened"
    case .mark:
      model.safety.checkpoint(model)
      if model.safety.mark != nil { outcome = "applied" }
    case .checkpoint, .runMemory, .runDisk:
      guard let run = request.session,
        model.sessions.rows.contains(where: { $0.id == run && $0.state == .running })
      else { return }
      let success =
        action == .checkpoint
        ? model.sessions.checkpoint(runID: run, at: Date())
        : model.sessions.tracker.setBudgets(
          runID: run, memoryBytes: request.memoryBytes,
          diskBytes: request.diskBytes)
      if success { outcome = "applied" }
    case .memory, .disk:
      guard let index = model.roots.firstIndex(where: { $0.id == proposal.request.project }),
        let gib = proposal.request.gib
      else { return }
      let root = model.roots[index]
      if action == .memory {
        guard !root.shared else { return }
        model.roots[index].memoryLimit = Int64(gib) << 30
      } else {
        guard let state = model.states[root.id], state.available, let total = state.total else {
          model.message = "The project is not live. The disk budget did not change."
          return
        }
        model.roots[index].diskLimit = Int64(gib) << 30
        model.roots[index].diskBaseline = total
      }
      model.applyRoots(save: !model.testing)
      outcome = "applied"
    }
  }

  func answer(_ request: AgentRequest, current: String?, model: Monitor, preview: Bool = false)
    -> AgentReply
  {
    guard mode != .off, model.active, !model.demo, !model.benchmark else { return .unavailable }
    guard request.valid else { return AgentReply("Invalid request.", isError: true) }
    let root = model.roots.first { $0.id == request.project }
    if request.project != nil && root == nil {
      return AgentReply("Unknown project. Refresh highwater_projects.", isError: true)
    }
    if preview && !request.tool.isReadOnly { return .unavailable }
    if !preview {
      lastAccess = Date()
      if request.tool.isReadOnly { record(request, status: "read") }
    }
    var result: Object = ["observedAt": model.clock.ISO8601Format(), "agentAccess": mode.rawValue]
    result["schemaVersion"] = 1
    result["sampleAgeSeconds"] = model.workers.last.map {
      max(0, Int(Date().timeIntervalSince($0)))
    }
    let page = request.offset ?? 0
    func rows<T>(_ list: [T], _ project: (T) -> Object) {
      var entries = list.dropFirst(page).prefix(request.limit ?? 12).map(project)
      while entries.count > 1,
        (try? JSONSerialization.data(withJSONObject: entries).count) ?? 12000 > 10240
      {
        entries.removeLast()
      }
      result["rows"] = entries
      if page + entries.count < list.count { result["nextOffset"] = page + entries.count }
    }

    switch request.tool {
    case .overview, .health:
      result["memoryUsedBytes"] = model.power.memoryBytes
      result["systemCPUPercent"] = model.power.cpuPercent
      result["projectCount"] = model.roots.count
      result["activeIncidentCount"] =
        model.safety.active.filter {
          shareTraffic || $0.family != DetectionRule.upload.rawValue
        }.count
      result["runningSessions"] = model.sessions.rows.filter { $0.state == .running }.count
      result["homeAvailableBytes"] = model.capacity
      result["lastCapacityCheck"] = model.lastVolume?.ISO8601Format()
      if let home = model.safety.volumes.first(where: { $0.home }),
        let decision = model.safety.decisions[home.id]
      {
        result["homeReserveBytes"] = decision.reserveBytes
        if home.bytes != nil { result["estimatedMinutesToReserve"] = decision.etaMinutes }
      }
      result["memoryPressure"] = model.pressure
      result["processCoverage"] = model.workers.snapshot?.coverage.rawValue
      result["swapUsedBytes"] = model.workers.snapshot?.swapUsedBytes
      result["networkCoverage"] =
        model.transfers.latest?.coverage.rawValue
        ?? (model.transfers.enabled ? "warming" : "disabled")
      result["mark"] = model.safety.mark?.at.ISO8601Format()
      result["currentProject"] = model.roots.first { $0.id == current }?.id
      result["historyAvailable"] = !model.safety.failed
      if let pending { result["pendingReview"] = pending.request.action?.rawValue }
    case .projects:
      rows(model.roots) { summary($0, model: model) }
    case .inspect:
      guard let root else { return AgentReply("Missing project.", isError: true) }
      result["project"] = summary(root, model: model)
      if let state = model.states[root.id], state.available {
        var folders = [String: Int64]()
        for delta in state.changes where delta.date >= model.clock.addingTimeInterval(-300) {
          folders[delta.id, default: 0] += delta.bytes
        }
        result["topFolderChanges5mBytes"] = folders.values.sorted { $0.magnitude > $1.magnitude }
          .prefix(8).map { $0 }
        result["folderDetailTruncated"] =
          state.truncated || state.diagnostics?.detailTruncated == true || folders.count > 8
        result["netObservedFileCount1m"] = state.netFiles(
          since: model.clock.addingTimeInterval(-60))
        result["diskDeltaSinceMarkBytes"] = state.history.delta(
          .mark, now: model.clock, mark: model.safety.mark?.projects[root.id])
      }
      let workers = model.workers.owned.filter { $0.projectID == root.id }.sorted {
        ($0.footprintBytes ?? -1) > ($1.footprintBytes ?? -1)
      }
      result["workers"] = workers.prefix(12).map { worker -> Object in
        var item: Object = [
          "evidence": worker.evidence.rawValue, "coverage": worker.coverage.rawValue,
          "possibleLeak": worker.possibleLeak, "fastGrowth": worker.fastGrowth,
          "listeningPortCount": worker.listeningPorts.count,
          "recentMinuteLowBytes": Array(worker.minuteLows.suffix(6)),
        ]
        item["memoryBytes"] = worker.footprintBytes
        item["cpuPercent"] = worker.cpuPercent
        item["deletedOpenBytes"] = worker.deletedOpenBytes
        item["session"] = worker.runID
        return item
      }
      result["moreWorkers"] = workers.count > 12
      result["interpretation"] =
        "Use assignment evidence. Disk change is shared by concurrent sessions and is not proof of the writer. Missing readings are unknown."
    case .incidents:
      rows(
        model.safety.records.filter {
          (shareTraffic || $0.family != DetectionRule.upload.rawValue)
            && (root == nil || root?.id == $0.projectID)
        }
      ) { incident in
        var item: Object = [
          "family": incident.family, "severity": incident.severity.rawValue,
          "state": incident.state.rawValue, "stale": incident.stale,
          "firstSeen": incident.firstSeen.ISO8601Format(),
          "lastSeen": incident.lastSeen.ISO8601Format(),
        ]
        item["project"] = incident.projectID
        item["measured"] = incident.measured
        item["threshold"] = incident.threshold
        item["resolvedAt"] = incident.resolvedAt?.ISO8601Format()
        item["peak"] = incident.peak
        if incident.markedExpected { item["markedExpected"] = true }
        if case .listeners(let ports, let truncated) = incident.evidence {
          item["observedListeningPorts"] = ports
          item["portsTruncated"] = truncated
        }
        return item
      }
    case .sessions:
      rows(
        model.sessions.archive.filter { root == nil || root?.id == $0.project }.sorted {
          $0.start > $1.start
        }
      ) { record in
        let live = model.sessions.rows.first { $0.id == record.id }
        var item: Object = [
          "session": record.id, "project": record.project, "start": record.start.ISO8601Format(),
          "workersObserved": record.count, "overlaps": record.overlap, "partial": record.partial,
          "state": live?.state.rawValue ?? (record.end == nil ? "unknown" : "ended"),
        ]
        item["end"] = record.end?.ISO8601Format()
        item["peakMemoryBytes"] = record.peak
        item["sharedProjectDeltaBytes"] = record.disk
        item["survivors"] = live?.survivors.count
        item["survivorBytes"] = live?.survivorBytes
        if shareTraffic {
          item["sentBytes"] = record.outbound
          item["receivedBytes"] = record.inbound
        }
        return item
      }
    case .apps:
      guard shareApps else {
        return AgentReply("Enable sharing of app totals in Highwater Settings.", isError: true)
      }
      let usage = model.workers.applications
      result["sampledAt"] = model.workers.snapshot?.observedAt.ISO8601Format()
      result["censusComplete"] = model.workers.snapshot?.censusComplete
      result["interpretation"] =
        "Agents overlap their host apps. Do not add agent totals to app totals. PTY ownership is estimated."
      rows(usage.agents + usage.apps) { app in
        var row: Object = [
          "name": app.name, "group": app.id.hasPrefix("agent:") ? "agent" : "app",
          "terminalCount": app.terminalCount, "processCount": app.total.count,
          "partial": app.total.partial,
        ]
        row["memoryBytes"] = app.total.bytes
        row["cpuPercent"] = app.total.cpu
        row["agentBytes"] = app.agents.bytes
        row["appBytes"] = app.application.bytes
        row["otherTerminalBytes"] = app.terminals.bytes
        return row
      }
    case .workers:
      let current = model.sessions.rows.flatMap { run in run.workers.map { (run, $0) } }
      let allowed = Set(
        current.compactMap { run, worker in
          worker.canStop
            ? Target(identity: worker.identity, run: run.id, project: run.projectID) : nil
        })
      handles = handles.filter { allowed.contains($0.key) }
      rows(current.filter { root == nil || $0.0.projectID == root?.id }) { run, worker in
        var row: Object = [
          "project": run.projectID, "session": run.id, "root": worker.isRoot,
          "survivor": run.state == .ended,
          "lastSeen": worker.lastSeen.ISO8601Format(),
        ]
        row["memoryBytes"] = worker.footprintBytes
        if !preview && mode == .review && worker.canStop {
          let target = Target(identity: worker.identity, run: run.id, project: run.projectID)
          let token = handles[target] ?? UUID().uuidString
          handles[target] = token
          row["worker"] = token
        }
        return row
      }
    case .propose, .reserve, .release, .cleanupReview:
      guard mode == .review else {
        return AgentReply("Read only. Enable Review requests in Highwater Settings.", isError: true)
      }
      let workerRun = request.action == .stop ? target(request, model: model)?.run : nil
      if request.action == .memory && root?.shared == true {
        return AgentReply("Shared folders do not have memory budgets.", isError: true)
      }
      prune(model)
      if pending?.expired == true { discard("expired") }
      let id = request.requestID.flatMap(UUID.init(uuidString:)) ?? UUID()
      if let receipt = receipts[id] {
        guard receipt.request == request else { return .unavailable }
        result.merge(receipt.object) { _, new in new }
      } else {
        if request.action == .stop && workerRun == nil {
          return AgentReply("Worker unavailable. Refresh highwater_workers.", isError: true)
        }
        let automatic = allowed(request, model: model, workerRun: workerRun)
        let queue = [pending].compactMap { $0 } + waiting
        if let prior = queue.first(where: { $0.request == request }) {
          result.merge(receipts[prior.id]?.object ?? [:]) { _, new in new }
        } else {
          if !automatic, !queue.isEmpty,
            queue.count >= 8 || request.clientID == nil
              || queue.contains(where: {
                $0.request.clientID == nil || $0.request.clientID == request.clientID
              })
          {
            return AgentReply("Another request is pending. No change made.", isError: true)
          }
          let proposal = Proposal(id: id, request: request)
          guard startReceipt(proposal) else {
            return AgentReply("Too many requests. Try later.", isError: true)
          }
          if automatic {
            complete(id, "authorized")
            apply(proposal, model: model, trusted: true)
          } else if pending == nil {
            present(proposal)
          } else {
            waiting.append(proposal)
          }
          result.merge(receipts[id]?.object ?? [:]) { _, new in new }
        }
      }
    case .requestStatus:
      if !preview { prune(model) }
      guard let id = request.requestID.flatMap(UUID.init(uuidString:)), let receipt = receipts[id],
        request.clientID != nil, receipt.request.clientID == request.clientID
      else {
        return AgentReply(
          "Unknown request for this client.", isError: true, code: "unknown_request")
      }
      result.merge(receipt.object) { _, new in new }
    case .power: result["power"] = model.power.summary()
    case .processes, .ports:
      let entries = model.workers.live.filter {
        (root == nil || $0.projectID == root?.id)
          && (request.tool == .processes || !$0.listeningPorts.isEmpty)
      }.sorted { ($0.footprintBytes ?? -1) > ($1.footprintBytes ?? -1) }
      result["coverage"] = model.workers.snapshot?.coverage.rawValue
      result["cpuUnit"] = "percent of one core"
      rows(entries) { item in
        var row: Object = ["coverage": item.coverage.rawValue, "evidence": item.evidence.rawValue]
        row["process"] = processIDs[item.id]
        row["project"] = item.projectID
        row["session"] = item.runID
        row["memoryBytes"] = item.footprintBytes
        row["cpuPercent"] = item.cpuPercent
        row["observedListeningPorts"] = Array(item.listeningPorts.prefix(16))
        return row
      }
    case .agents:
      rows(model.workers.agents.live) { item in
        var row: Object = ["partial": item.partial, "workers": item.session.members.count]
        if shareApps {
          row["name"] = item.session.name
          row["host"] = item.session.host
        }
        row["session"] = item.session.runID
        row["process"] = processIDs[item.session.id]
        row["memoryBytes"] = item.session.total.bytes
        row["cpuPercent"] = item.session.total.cpu
        row["writeBytesPerSecond"] = item.writeRate
        return row
      }
    case .timeline:
      let history = model.flight.history.filter {
        (shareTraffic || $0.family != .upload)
          && (root == nil || root?.id == $0.project?.uuidString)
      }
      result["oldestAvailable"] = history.last?.at.ISO8601Format()
      result["newestAvailable"] = history.first?.at.ISO8601Format()
      rows(history) { $0.redacted }
    case .reclaim, .anomalies:
      if request.tool == .reclaim {
        let scan = model.reclaim.current(model)
        result["storageScan"] = scan.map { $0.partial ? "partial" : "complete" } ?? "notRun"
        result["storageScannedAt"] = scan?.checked.ISO8601Format()
        result["scanning"] = model.reclaim.scanning
      }
      let list =
        request.tool == .reclaim
        ? model.reclaim.candidates(model: model) : model.detection.anomalies()
      rows(
        list.filter { row in
          guard let root else { return true }
          return (row["project"] as? String ?? row["projectID"] as? String) == root.id
        }
      ) { $0 }
    case .events:
      if !preview { updateFeed(model) }
      result.merge(feed.read(request.cursor, limit: request.limit ?? 12)) { _, new in new }
    case .compareRuns:
      rows(model.detection.comparisons(session: request.session, baseline: request.baseline)) { $0 }
    case .storage:
      result["weekly"] = model.weekly.summary(project: request.project)
      result["homeAvailableBytes"] = model.capacity
      rows(model.roots.filter { root == nil || root?.id == $0.id }) { summary($0, model: model) }
    case .network:
      guard shareTraffic else { return AgentReply("Network sharing is off.", isError: true) }
      let sample = model.transfers.latest
      result["coverage"] =
        sample?.coverage.rawValue ?? (model.transfers.enabled ? "warming" : "disabled")
      result["sampledAt"] = sample?.observedAt?.ISO8601Format()
      if root == nil, let history = sample?.history {
        result["dayStart"] = history.day?.ISO8601Format()
        result["observedSecondsToday"] = history.today.seconds
        result["sentTodayBytes"] = history.today.mac?.sentBytes
        result["receivedTodayBytes"] = history.today.mac?.receivedBytes
        result["partialDay"] = history.today.partial
      }
      if root == nil, let interval = sample?.interval {
        result["intervalSeconds"] = interval.seconds
        result["sentBytes"] = interval.mac.sentBytes
        result["receivedBytes"] = interval.mac.receivedBytes
      }
      rows(model.roots.filter { root == nil || root?.id == $0.id }) { project in
        var entry: Object = ["project": project.id]
        entry["sent5mBytes"] = sample?.projects[project.id]?.fiveMinutes?.sentBytes
        entry["received5mBytes"] = sample?.projects[project.id]?.fiveMinutes?.receivedBytes
        return entry
      }
    case .capacity, .preflight, .reservations:
      if !preview { prune(model) }
      let advice = plan.advise(request, load: model.currentLoad)
      result["status"] = advice.status
      result["reasons"] = advice.reasons
      result["recommendedParallelism"] = advice.count
      result["reservedWorkers"] = plan.used
      result["workerLimit"] = plan.limit
      result["advisoryOnly"] = true
      result["retryAfterSeconds"] = 10
      if request.tool == .reservations {
        rows(plan.claims) { claim in
          var row: Object = [
            "workers": claim.workers, "task": claim.task,
            "memoryBytes": claim.memory, "diskBytes": claim.disk,
            "expiresInSeconds": max(0, Int(claim.expires - ProcessInfo.processInfo.systemUptime)),
          ]
          if request.clientID == claim.owner { row["reservationID"] = claim.id }
          return row
        }
      }
    }
    guard JSONSerialization.isValidJSONObject(result),
      let data = try? JSONSerialization.data(
        withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]),
      data.count <= 12000
    else { return AgentReply("Snapshot unavailable or too large.", isError: true) }
    return AgentReply(String(decoding: data, as: UTF8.self))
  }

  private func summary(_ root: Root, model: Monitor) -> Object {
    let state = model.states[root.id]
    var value: Object = [
      "project": root.id, "shared": root.shared, "diskCoverage": state?.health ?? "Warming",
    ]
    value["lastDiskObservation"] = state?.updated?.ISO8601Format()
    if let state, state.available {
      value["allocatedBytes"] = state.total
      value["diskDelta5mBytes"] = state.history.delta(.recent, now: model.clock)
      value["diskSeriesStart"] = state.history.samples.first {
        $0.epoch == state.history.samples.last?.epoch
      }?.date.ISO8601Format()
      if let baseline = root.diskBaseline, let bytes = state.total, root.diskLimit != nil {
        value["changeSinceDiskBudgetBytes"] = bytes - baseline
      }
    }
    value["workerCount"] = state?.workers
    value["memoryBytes"] = state?.currentMemory
    value["cpuPercent"] = state?.cpu
    value["memoryLimitBytes"] = root.memoryLimit
    value["diskGrowthLimitBytes"] = root.diskLimit
    value["processObservation"] = model.workers.last?.ISO8601Format()
    if let state, state.currentMemory != nil {
      value["memoryDelta5mBytes"] = state.memory.delta(.recent, now: model.clock)
      value["memorySeriesStart"] = state.memory.samples.first {
        $0.epoch == state.memory.samples.last?.epoch
      }?.date.ISO8601Format()
    }
    if shareTraffic, let estimate = model.transfers.latest?.projects[root.id] {
      value["transferCoverage"] = estimate.coverage.rawValue
      value["sent5mBytes"] = estimate.fiveMinutes?.sentBytes
      value["received5mBytes"] = estimate.fiveMinutes?.receivedBytes
    }
    return value
  }
}
