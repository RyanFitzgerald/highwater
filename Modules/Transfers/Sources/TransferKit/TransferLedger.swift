import Foundation

/// Pure interval accounting. The helper reports deltas, including a startup
/// block with no usable start boundary. Never subtract adjacent rows.
struct TransferLedger {
  private enum Scope: Hashable {
    case project(String)
    case run(String)
  }

  private struct History {
    struct Interval {
      let start: TimeInterval
      let end: TimeInterval
      let bytes: TransferBytes
      let complete: Bool
    }
    var recent: [Interval] = []
    var estimate = TransferEstimate(
      coverage: .warming, fiveMinutes: nil, total: nil, totalIsPartial: false)
    var open = false
    var recovering = false

    mutating func interrupt() {
      recent.removeAll()
      recovering = false
      estimate = TransferEstimate(
        coverage: .partial, fiveMinutes: nil, total: estimate.total, totalIsPartial: true)
    }

    mutating func add(
      _ bytes: TransferBytes?, start: TimeInterval, end: TimeInterval,
      complete: Bool, threshold: Int64
    ) throws {
      // Keep whole intervals only. The helper cannot divide a delta at a
      // fractional boundary. Allow 250 ms for scheduling jitter.
      recent.removeAll { $0.start < end - 300.25 }
      var total = estimate.total
      if let bytes {
        recent.append(Interval(start: start, end: end, bytes: bytes, complete: complete))
        total = try total?.adding(bytes) ?? bytes
      }
      var sum: TransferBytes?
      var next = recent.first?.start
      var continuous = complete
      for interval in recent {
        if !interval.complete || next != interval.start { continuous = false }
        next = interval.end
        sum = try sum?.adding(interval.bytes) ?? interval.bytes
      }
      let full = continuous && next == end && end - (recent.first?.start ?? end) >= 299.75
      estimate = TransferEstimate(
        coverage: full ? .live : (continuous && !estimate.totalIsPartial ? .warming : .partial),
        fiveMinutes: sum, total: total,
        totalIsPartial: estimate.totalIsPartial || !complete)
      guard full, let sent = sum?.sentBytes else {
        recovering = false
        return
      }
      if sent >= threshold { open = true }
      // ceil(4 * threshold / 5), without a multiplication that can overflow.
      if open && sent < threshold - threshold / 5 {
        open = !recovering
        recovering = open
      } else {
        recovering = false
      }
    }
  }

  private struct Census {
    var owners: [Int32: TransferOwner] = [:]
    var members: [Int32: TransferAppMember] = [:]
    var partialApps: Set<String> = []
    var invalid: Set<Scope> = []
    var complete = false
    var uptime: TimeInterval = -.infinity
  }

  private struct Sample {
    let start: TimeInterval
    let end: TimeInterval
    let date: Date
    var matching: [Int32: TransferOwner]
    let members: [Int32: TransferAppMember]
    let partialApps: Set<String>
    var invalid: Set<Scope>
    let complete: Bool
  }

  let uid: UInt32
  var threshold: Int64 = 500 * 1_048_576
  private var census = Census()
  private var previous: Census?
  private var pending: Sample?
  private var history: [Scope: History] = [:]
  private var runProjects: [String: String] = [:]
  private var ended: Set<String> = []
  private(set) var interval: TransferInterval?
  private(set) var observedAt: Date?
  private(set) var lastComplete: TimeInterval?
  private(set) var partial = true
  private(set) var headerTime: TimeInterval?

  init(uid: UInt32) { self.uid = uid }

  private func scopes(_ owner: TransferOwner) -> [Scope] {
    var result: [Scope] = [.project(owner.projectID)]
    if let runID = owner.runID { result.append(.run(runID)) }
    return result
  }

  mutating func update(
    _ owners: [TransferOwner], members: [TransferAppMember] = [],
    uptime: TimeInterval, complete: Bool
  ) throws {
    guard owners.count <= NettopParser.rowLimit, members.count <= NettopParser.rowLimit else {
      throw TransferFailure.limit
    }
    guard uptime.isFinite, uptime >= census.uptime else {
      interrupt()
      return
    }
    var current = Census(complete: complete, uptime: uptime)
    var seen: Set<Int32> = []
    var conflicts: Set<String> = []
    for owner in owners {
      guard owner.process.eligible(uid: uid), !owner.projectID.isEmpty, owner.runID != ""
      else { continue }
      if let run = owner.runID {
        guard !ended.contains(run) else { continue }
        if let existing = runProjects[run], existing != owner.projectID {
          conflicts.insert(run)
          current.invalid.formUnion(scopes(owner))
          current.invalid.insert(.project(existing))
          continue
        }
        runProjects[run] = owner.projectID
      }
      if !seen.insert(owner.pid).inserted {
        if let prior = current.owners.removeValue(forKey: owner.pid) {
          current.invalid.formUnion(scopes(prior))
        }
        current.invalid.formUnion(scopes(owner))
      } else {
        current.owners[owner.pid] = owner
      }
    }
    guard runProjects.count + ended.count <= 4_096 else { throw TransferFailure.limit }
    if !conflicts.isEmpty {
      current.owners = current.owners.filter { owner in
        guard let run = owner.value.runID else { return true }
        return !conflicts.contains(run)
      }
    }
    seen.removeAll(keepingCapacity: true)
    for member in members where !member.appID.isEmpty {
      let pid = member.process.pid
      guard seen.insert(pid).inserted, member.process.eligible(uid: uid) else {
        if let prior = current.members.removeValue(forKey: pid) {
          current.partialApps.insert(prior.appID)
        }
        current.partialApps.insert(member.appID)
        continue
      }
      current.members[pid] = member
    }
    // An assignment can change and change back between two helper samples.
    if var prior = previous {
      prior.complete = prior.complete && complete && uptime - census.uptime <= 15
      prior.invalid.formUnion(current.invalid)
      for (pid, owner) in prior.owners where current.owners[pid] != owner {
        prior.invalid.formUnion(scopes(owner))
        prior.owners.removeValue(forKey: pid)
      }
      prior.partialApps.formUnion(current.partialApps)
      for (pid, member) in prior.members where current.members[pid] != member {
        prior.partialApps.insert(member.appID)
        prior.members.removeValue(forKey: pid)
      }
      previous = prior
    }
    census = current
  }

  /// At header N, commit N-1 with its own endpoints. The still open block
  /// must never use the census or clock from the next interval.
  mutating func boundary(
    _ block: [Int32: TransferBytes]?, rejectedRows: Int = 0, at now: TimeInterval,
    date: Date, verify: (TransferProcess) -> Bool
  ) throws {
    if let start = headerTime {
      guard (12...18).contains(now - start), let block else { throw TransferFailure.cadence }
      if !block.isEmpty {
        if lastComplete != nil, let pending {
          try commit(block, rejectedRows: rejectedRows, sample: pending)
        }
        lastComplete = now
      } else if pending != nil {
        clearWindows()
      }
    } else if block != nil {
      throw TransferFailure.cadence
    }

    var endpoint = census
    if !(0...15).contains(now - census.uptime) {
      endpoint = Census()
    }
    for (pid, owner) in endpoint.owners where !verify(owner.process) {
      endpoint.owners.removeValue(forKey: pid)
      endpoint.invalid.formUnion(scopes(owner))
    }
    // Reuse the project check when the same process also belongs to an app.
    for (pid, member) in endpoint.members {
      if endpoint.owners[pid]?.process == member.process { continue }
      if !verify(member.process) {
        endpoint.members.removeValue(forKey: pid)
        endpoint.partialApps.insert(member.appID)
      }
    }
    if let previous, let start = headerTime {
      var matching: [Int32: TransferOwner] = [:]
      var invalid = previous.invalid.union(endpoint.invalid)
      for (pid, owner) in endpoint.owners {
        if previous.owners[pid] == owner {
          matching[pid] = owner
        } else {
          invalid.formUnion(scopes(owner))
        }
      }
      for (pid, owner) in previous.owners where endpoint.owners[pid] != owner {
        invalid.formUnion(scopes(owner))
      }
      var partialApps = previous.partialApps.union(endpoint.partialApps)
      let members = endpoint.members.filter { pid, member in
        if previous.members[pid] == member { return true }
        partialApps.insert(member.appID)
        return false
      }
      for (pid, member) in previous.members where endpoint.members[pid] != member {
        partialApps.insert(member.appID)
      }
      pending = Sample(
        start: start, end: now, date: date, matching: matching,
        members: members, partialApps: partialApps, invalid: invalid,
        complete: previous.complete && endpoint.complete)
    }
    previous = endpoint
    headerTime = now
  }

  private mutating func commit(
    _ rows: [Int32: TransferBytes], rejectedRows: Int, sample: Sample
  ) throws {
    // Count each valid row once, independent of project or app membership.
    let mac = try rows.values.reduce(TransferBytes(sentBytes: 0, receivedBytes: 0)) {
      try $0.adding($1)
    }
    var apps: [String: TransferBytes] = [:]
    var partialApps = sample.partialApps
    for (pid, member) in sample.members {
      let id = member.appID
      guard let bytes = rows[pid] else {
        partialApps.insert(id)
        continue
      }
      if !sample.complete { partialApps.insert(id) }
      apps[id] = try apps[id]?.adding(bytes) ?? bytes
    }
    var invalid = sample.invalid
    var sums: [Scope: TransferBytes] = [:]
    for (pid, owner) in sample.matching {
      guard let bytes = rows[pid] else {
        invalid.formUnion(scopes(owner))
        continue
      }
      for scope in scopes(owner) {
        sums[scope] = try sums[scope]?.adding(bytes) ?? bytes
      }
    }
    let scopes = Set(history.keys).union(sums.keys).union(invalid)
    guard scopes.count <= 4_096 else { throw TransferFailure.limit }
    // An overflow in one scope invalidates the whole block.
    var updated = history
    for scope in scopes {
      if case .run(let id) = scope, ended.contains(id) { continue }
      let complete = sample.complete && !invalid.contains(scope) && sums[scope] != nil
      try updated[scope, default: History()].add(
        sums[scope], start: sample.start, end: sample.end,
        complete: complete, threshold: threshold)
    }
    history = updated
    observedAt = sample.date
    interval = TransferInterval(
      seconds: sample.end - sample.start, mac: mac, rejectedRows: rejectedRows,
      apps: apps, partialApps: partialApps)
    partial =
      rejectedRows > 0 || !invalid.isEmpty
      || (!history.isEmpty && (!sample.complete || sums.isEmpty))
  }

  mutating func endRun(_ id: String) {
    guard runProjects.removeValue(forKey: id) != nil else { return }
    history.removeValue(forKey: .run(id))
    ended.insert(id)
    census.owners = census.owners.filter { $0.value.runID != id }
  }

  mutating func removeProject(_ id: String) {
    for run in runProjects.keys where runProjects[run] == id { endRun(run) }
    history.removeValue(forKey: .project(id))
    census.owners = census.owners.filter { $0.value.projectID != id }
    census.invalid.remove(.project(id))
    if var previous {
      previous.owners = previous.owners.filter { $0.value.projectID != id }
      previous.invalid.remove(.project(id))
      self.previous = previous
    }
    if var pending {
      pending.matching = pending.matching.filter { $0.value.projectID != id }
      pending.invalid.remove(.project(id))
      self.pending = pending
    }
  }

  private mutating func clearWindows() {
    for scope in history.keys { history[scope]?.interrupt() }
    partial = true
    interval = nil
    observedAt = nil
  }

  mutating func interrupt() {
    clearWindows()
    lastComplete = nil
    headerTime = nil
    previous = nil
    pending = nil
    census = Census()
  }

  func snapshot(state: TransferCoverage, reason: String?, pid: Int32?, retries: Int)
    -> TransferSnapshot
  {
    var projects: [String: TransferEstimate] = [:]
    var runs: [String: TransferEstimate] = [:]
    var alertRuns: [String: [String]] = [:]
    var alertBytes: [String: Int64] = [:]
    var stillAboveRecovery = Set<String>()
    if state == .live || state == .partial {
      for (scope, record) in history {
        switch scope {
        case .project(let id): projects[id] = record.estimate
        case .run(let id): runs[id] = record.estimate
        }
        guard record.open, record.estimate.coverage == .live,
          let bytes = record.estimate.fiveMinutes?.sentBytes
        else { continue }
        let project: String
        switch scope {
        case .project(let id): project = id
        case .run(let id):
          guard let idProject = runProjects[id] else { continue }
          project = idProject
          alertRuns[project, default: []].append(id)
        }
        // A project already includes all its run bytes.
        alertBytes[project] = max(alertBytes[project] ?? 0, bytes)
        if !record.recovering { stillAboveRecovery.insert(project) }
      }
    }
    let alerts = alertBytes.keys.sorted().map { id in
      TransferAlert(
        projectID: id, runIDs: (alertRuns[id] ?? []).sorted(),
        sentBytes: alertBytes[id] ?? 0, thresholdBytes: threshold,
        recovering: !stillAboveRecovery.contains(id))
    }
    return TransferSnapshot(
      interval: state == .live || state == .partial ? interval : nil,
      coverage: state, reason: reason, observedAt: observedAt,
      projects: projects, runs: runs, alerts: alerts, helperPID: pid, retries: retries)
  }
}
