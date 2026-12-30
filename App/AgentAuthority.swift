import Foundation
import ProcessKit
import RunKit

extension AgentAccess {
  struct Grant: Identifiable {
    let id: String
    let run: String
    var checkpoints = false
    var budgets = false
    var reservations = false
    var stop = false
    var hasActions: Bool { checkpoints || budgets || reservations || stop }
  }

  struct Receipt {
    let request: AgentRequest
    let id: UUID
    let created = ProcessInfo.processInfo.systemUptime
    var status = "pending"
    var reservationID: String?
    var expires: TimeInterval?
    var object: [String: Any] {
      var result: [String: Any] = ["status": status, "requestID": id.uuidString]
      result["reservationID"] = reservationID
      if status == "reserved", let expires {
        result["expiresInSeconds"] = max(0, Int(expires - ProcessInfo.processInfo.systemUptime))
      }
      if status == "pending" { result["message"] = "Pending human approval. No change made." }
      return result
    }
  }

  struct LogEntry: Identifiable, Codable {
    let id: UUID
    let date: Date
    let tool: String
    let run: String?
    let status: String
    let requestedBytes: Int64?
    var count: Int
  }

  func record(_ request: AgentRequest, status: String) {
    let tool = request.action?.rawValue ?? request.tool.rawValue
    let run = request.verifiedRunID
    if request.tool.isReadOnly,
      let i = log.firstIndex(where: {
        $0.tool == tool && $0.run == run && $0.status == status
          && Date().timeIntervalSince($0.date) < 60
      })
    {
      log[i].count += 1
    } else {
      log.insert(
        LogEntry(
          id: UUID(), date: Date(), tool: tool, run: run, status: status,
          requestedBytes: request.memoryBytes ?? request.diskBytes, count: 1), at: 0)
      if log.count > 256 {
        log.remove(at: log.lastIndex { $0.status == "read" } ?? (log.count - 1))
      }
    }
    auditDirty = true
  }

  func loadHistory(at path: URL) {
    auditURL = path
    guard let data = try? Data(contentsOf: path), data.count < 256_000,
      let list = try? JSONDecoder().decode([LogEntry].self, from: data)
    else { return }
    log = Array(list.filter { Date().timeIntervalSince($0.date) < 14 * 86400 }.prefix(256))
  }

  func flushHistory() {
    guard auditDirty, let url = auditURL else { return }
    auditDirty = false
    auditWriter.async { [log] in
      if log.isEmpty {
        try? FileManager.default.removeItem(at: url)
      } else {
        try? JSONEncoder().encode(log).write(to: url, options: .atomic)
      }
    }
  }

  func clearHistory() {
    invalidateAuthority()
    clearLog()
    receipts.removeAll()
    feed = AgentEvents()
    processIDs.removeAll()
  }

  func purge(project: String, runs: Set<String>) {
    func belongs(_ request: AgentRequest) -> Bool {
      request.project == project || request.session.map(runs.contains) == true
        || request.verifiedRunID.map(runs.contains) == true
    }
    waiting.removeAll { belongs($0.request) }
    if let pending, belongs(pending.request) { discard("revoked") }
    for grant in grants.values where runs.contains(grant.run) { revoke(grant.id) }
    for claim in plan.claims where claim.run.map(runs.contains) == true {
      _ = release(claim.id, owner: claim.owner)
    }
    receipts = receipts.filter { !belongs($0.value.request) }
    handles = handles.filter { $0.key.project != project }
    log.removeAll { $0.run.map(runs.contains) == true }
    feed = AgentEvents()
    auditDirty = true
    flushHistory()
  }

  func clearLog() {
    log.removeAll()
    auditDirty = true
    flushHistory()
    auditWriter.sync {}
  }

  func startReceipt(_ proposal: Proposal) -> Bool {
    let now = ProcessInfo.processInfo.systemUptime
    receipts = receipts.filter { now - $0.value.created < 900 }
    guard receipts.count < 512 else { return false }
    receipts[proposal.id] = Receipt(request: proposal.request, id: proposal.id)
    record(proposal.request, status: "requested")
    return true
  }

  func complete(_ id: UUID, _ status: String) {
    guard let receipt = receipts[id] else { return }
    receipts[id]?.status = status
    record(receipt.request, status: status)
    flushHistory()
  }

  func invalidateAuthority() {
    accessGeneration = UUID()
    for receipt in receipts.values
    where receipt.status == "reviewOpened" && receipt.request.action == .stop {
      complete(receipt.id, "revoked")
    }
    for item in waiting { complete(item.id, "revoked") }
    waiting.removeAll()
    discard("revoked")
    for claim in plan.claims { finish(claim.id, "revoked") }
    grants.removeAll()
    plan.prune(at: .infinity) { _ in false }
    handles.removeAll()
    feed = AgentEvents()
    priorSwap = nil
    swapRising = false
  }

  func revoke(_ owner: String) {
    grants[owner] = nil
    for claim in plan.claims where claim.owner == owner { finish(claim.id, "revoked") }
    plan.prune(at: -.infinity) { $0.owner != owner }
  }

  func binding(_ request: AgentRequest, model: Monitor) -> Grant? {
    guard mode == .review, model.active, !model.demo, !model.benchmark,
      let owner = request.clientID, let run = request.verifiedRunID,
      model.sessions.rows.contains(where: { $0.id == run && $0.state == .running }),
      model.sessions.tracker.isAgentClient(owner, boundTo: run)
    else { return nil }
    return Grant(id: owner, run: run)
  }

  func allowed(_ request: AgentRequest, model: Monitor, workerRun: String?) -> Bool {
    guard let bound = binding(request, model: model), let grant = grants[bound.id],
      grant.run == bound.run
    else { return false }
    if request.tool == .reserve || request.tool == .release { return grant.reservations }
    if request.action == .stop { return grant.stop && workerRun == bound.run }
    guard request.session == bound.run else { return false }
    switch request.action {
    case .checkpoint: return grant.checkpoints
    case .runMemory, .runDisk: return grant.budgets
    default: return false
    }
  }

  func finish(_ reservationID: String, _ status: String) {
    let ids = receipts.values.filter {
      $0.reservationID == reservationID && $0.status == "reserved"
    }.map(\.id)
    for id in ids { complete(id, status) }
  }

  @discardableResult func release(_ id: String, owner: String) -> Bool {
    guard plan.release(id, owner: owner) else { return false }
    finish(id, "released")
    return true
  }

  func performOperation(_ proposal: Proposal, model: Monitor) {
    let request = proposal.request
    let id = proposal.id
    if request.tool == .cleanupReview {
      model.open(.reclaim)
      complete(id, "reviewOpened")
      return
    }
    prune(model)
    guard let owner = request.clientID, model.sessions.tracker.isAgentClientActive(owner),
      request.verifiedRunID == nil || binding(request, model: model) != nil
    else {
      complete(id, "failed")
      return
    }
    if request.tool == .release, let claim = request.reservationID {
      complete(id, release(claim, owner: owner) ? "released" : "failed")
    } else if let claim = plan.reserve(
      request, owner: owner, run: request.verifiedRunID,
      at: ProcessInfo.processInfo.systemUptime, load: model.currentLoad)
    {
      finish(claim.id, "renewed")
      receipts[id]?.reservationID = claim.id
      receipts[id]?.expires = claim.expires
      complete(id, "reserved")
    } else {
      complete(id, "failed")
      model.message = "Capacity changed or the reservation is no longer available."
    }
  }

  func prune(_ model: Monitor) {
    let tracker = model.sessions.tracker
    let before = plan.claims
    let now = ProcessInfo.processInfo.systemUptime
    plan.prune(at: now) { claim in
      if let run = claim.run { return tracker.isAgentClient(claim.owner, boundTo: run) }
      return tracker.isAgentClientActive(claim.owner)
    }
    for claim in before where !plan.claims.contains(where: { $0.id == claim.id }) {
      finish(claim.id, claim.expires <= now ? "expired" : "revoked")
    }
    if !grants.isEmpty {
      grants = grants.filter { tracker.isAgentClient($0.key, boundTo: $0.value.run) }
    }
  }

  func maintain(_ model: Monitor) {
    guard mode != .off else { return }
    prune(model)
    if pending?.expired == true { discard("expired") }
    if let snapshot = model.workers.snapshot, snapshot.observedAt != lastCensus {
      lastCensus = snapshot.observedAt
      var next = [ProcessInstanceID: String]()
      for worker in snapshot.processes.prefix(4096) {
        next[worker.id] = processIDs[worker.id] ?? UUID().uuidString
      }
      processIDs = next
      if let swap = snapshot.swapUsedBytes {
        if let old = priorSwap, snapshot.observedAt.timeIntervalSince(old.0) <= 60 {
          swapRising = swap > old.1 && swap - old.1 > 128 * 1024 * 1024
        } else {
          swapRising = false
        }
        priorSwap = (snapshot.observedAt, swap)
      }
    }
    if model.clock.timeIntervalSince(lastFlush) >= 60 {
      lastFlush = model.clock
      log.removeAll { model.clock.timeIntervalSince($0.date) > 14 * 86400 }
      flushHistory()
    }
    if let lastAccess, model.clock.timeIntervalSince(lastAccess) < 60 { updateFeed(model) }
  }

  func updateFeed(_ model: Monitor) {
    if let snapshot = model.workers.snapshot {
      let ports = snapshot.censusComplete ? Set(snapshot.processes.flatMap(\.listeningPorts)) : nil
      feed.observePorts(ports, at: snapshot.observedAt)
    }
    let events = Array(
      model.flight.history.lazy.filter { self.shareTraffic || $0.family != .upload }.prefix(128))
    feed.update(events, slots: max(0, plan.limit - plan.used), at: model.clock)
  }
}
