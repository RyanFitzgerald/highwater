import AppKit
import DiskKit
import HighwaterCore
import PlatformKit
import ProcessKit
import SafetyKit
import SwiftUI

enum DetectionRule: String, CaseIterable, Codable {
  case memory = "Memory trend"
  case restart = "Restart loop"
  case duplicate = "Duplicate service"
  case files = "Rapid file creation"
  case growth = "Rapid allocation"
  case survivor = "Workers still running"
  case regression = "Run regression"
  case upload = "Unusual upload"
  case cpu = "High CPU"
  case idle = "High CPU during absence"
  case thermal = "Sustained thermal pressure"

  var detail: String {
    switch self {
    case .memory: "2 GiB growth across five 30-second medians or eleven minute lows"
    case .restart: "5 starts on the same port in 2 minutes"
    case .duplicate: "Multiple listeners for the same executable on different ports"
    case .files: "1,000 net new files in 5 minutes"
    case .growth: "1 GiB of net project growth in 5 minutes"
    case .survivor: "2 minutes after the tracked process exits"
    case .regression: "30% slower than 5 matches and beyond 3 median absolute deviations"
    case .upload: "500 MiB sent in 5 minutes with transfer monitoring on"
    case .cpu: "200% of one core on average for 5 minutes"
    case .idle: "200% CPU over 5 minutes without keyboard or mouse input"
    case .thermal: "Serious or critical for 5 minutes across the Mac"
    }
  }

  var advice: String {
    switch self {
    case .memory: "Growth can be intentional. Inspect the process and its memory lows."
    case .restart: "Only observed listeners count. Check for a startup error."
    case .duplicate: "Services can be intentional. Check their ports and parents."
    case .files, .growth:
      "Net change excludes moves within the project. Check the largest folders. The writer is unknown."
    case .survivor: "A server may be intentional. Inspect the workers or select Keep running."
    case .regression: "Other work can affect elapsed time. Compare runs before you change settings."
    case .upload: "The estimate can include LAN traffic and miss unassigned bytes. Inspect Network."
    case .cpu: "Builds can use several cores. Inspect the busiest processes."
    case .idle: "An unattended build may be intentional. Check active sessions."
    case .thermal: "The cause is unknown. Inspect power and CPU use."
    }
  }

  var unit: String {
    switch self {
    case .memory, .upload, .growth: "bytes"
    case .regression, .cpu, .idle: "percent"
    case .thermal: "seconds"
    default: "count"
    }
  }
}

struct DetectionPreferences: Codable {
  var disabled: Set<DetectionRule> = [.idle]
  var overrides = [String: [String: Bool]]()
  var snooze: Date?

  func enabled(_ rule: DetectionRule, project: String?) -> Bool {
    if let project, let value = overrides[project]?[rule.rawValue] { return value }
    return !disabled.contains(rule)
  }
}

@MainActor @Observable final class DetectionModel {
  private static let preferenceKey = "Highwater.detectionRules"
  var preferences: DetectionPreferences {
    didSet {
      if let defaults, let data = try? JSONEncoder().encode(preferences) {
        defaults.set(data, forKey: Self.preferenceKey)
      }
    }
  }
  @ObservationIgnored private let defaults: UserDefaults?
  @ObservationIgnored private weak var monitor: Monitor?
  @ObservationIgnored private var listeners = ListenerHistory()
  @ObservationIgnored private var last: Double?
  @ObservationIgnored private var epoch: UInt64?
  @ObservationIgnored private var hotSince: Double?
  @ObservationIgnored private var listenerStart: Double?
  private var expectedServices = [String: (incident: String, signature: Set<ListenerSignature>)]()
  @ObservationIgnored private var regressionRuns = [String: String]()

  init(defaults: UserDefaults? = .standard) {
    self.defaults = defaults
    preferences =
      defaults?.data(forKey: Self.preferenceKey).flatMap {
        try? JSONDecoder().decode(DetectionPreferences.self, from: $0)
      } ?? DetectionPreferences()
  }

  func reset(resetPreferences: Bool = false) {
    expectedServices.removeAll()
    listeners = ListenerHistory()
    last = nil
    epoch = nil
    hotSince = nil
    listenerStart = nil
    regressionRuns.removeAll()
    monitor = nil
    if resetPreferences { preferences = DetectionPreferences() }
  }

  func allowsNotification(_ family: String, project: String?, at now: Date) -> Bool {
    guard let rule = DetectionRule(rawValue: family) else { return true }
    let delivery = NotificationPreferences(defaults: defaults ?? .standard)
    return preferences.enabled(rule, project: project)
      && (preferences.snooze ?? .distantPast) <= now
      && !delivery.isQuiet(at: now)
  }

  func markExpected(_ incident: Incident, review: ServiceReview, in model: Monitor) {
    guard !model.demo, !model.benchmark, model.active, let id = incident.projectID,
      let current = ServiceReview(incident, model: model), current.signature == review.signature,
      let closed = model.safety.engine.markExpected(id: incident.id, at: Date())
    else { return }
    expectedServices[id] = (closed.id, current.signature)
    model.safety.save(closed)
  }

  func isExpected(_ incident: Incident) -> Bool {
    guard let project = incident.projectID else { return false }
    return expectedServices[project]?.incident == incident.id
  }

  func undoExpected(_ incident: Incident, in model: Monitor) {
    guard isExpected(incident), let project = incident.projectID else { return }
    expectedServices[project] = nil
    // Only a newer census can open a new incident. Reusing the original
    // timestamp would overwrite the history entry the user just closed.
    guard let timestamp = model.workers.snapshot?.observedAt, timestamp > incident.firstSeen,
      (0...20).contains(Date().timeIntervalSince(timestamp)) else { return }
    last = nil
    tick(model)
    if let active = model.safety.active.first(where: {
      $0.family == incident.family && $0.projectID == project
    }) { model.safety.selected = active.id }
  }

  func refreshComparisons(_ model: Monitor) {
    regressionRuns.removeAll()
    last = nil
    tick(model)
  }

  func tick(_ model: Monitor) {
    monitor = model
    guard !model.demo, let snapshot = model.workers.snapshot, last != snapshot.uptime else {
      return
    }
    let now = snapshot.observedAt
    let ids = Set(model.roots.filter { !$0.shared }.map(\.id))
    if epoch != snapshot.epoch || snapshot.uptime - (last ?? snapshot.uptime) > 25
      || !snapshot.censusComplete
    {
      listeners = ListenerHistory()
      listenerStart = nil
      hotSince = nil
    }
    listenerStart = listenerStart ?? snapshot.uptime
    epoch = snapshot.epoch
    last = snapshot.uptime
    listeners.expire(at: snapshot.uptime, projects: ids)
    if !expectedServices.isEmpty { expectedServices = expectedServices.filter { ids.contains($0.key) } }
    regressionRuns = regressionRuns.filter { ids.contains($0.key) }
    if !model.testing && !model.benchmark && !Set(preferences.overrides.keys).isSubset(of: ids) {
      preferences.overrides = preferences.overrides.filter { ids.contains($0.key) }
    }
    let parents = Dictionary(
      snapshot.processes.map { ($0.id.pid, $0.id) }, uniquingKeysWith: { a, _ in a })
    for sample in snapshot.processes
    where !sample.listeningPorts.isEmpty && sample.evidence.budgetEligible {
      guard let project = sample.projectID, ids.contains(project), let image = sample.executableID,
        let parent = parents[sample.parentPID]
      else { continue }
      for port in sample.listeningPorts {
        let key = ListenerHistory.Key(
          project: project, image: image, parent: parent.key, port: port)
        let age = now.timeIntervalSince1970 - Double(sample.id.startSeconds)
        _ = listeners.observe(key, instance: sample.id.key, age: age, at: snapshot.uptime)
      }
    }

    func evaluate(
      _ rule: DetectionRule, _ id: String?, _ value: Int64?, _ limit: Int64,
      complete: Bool, context: String = "", evidence: Evidence? = nil
    ) {
      let valid = complete && value != nil
      let firing = valid && (value ?? 0) >= limit
      let scope = id ?? "mac"
      guard
        firing
          || model.safety.active.contains(where: {
            $0.family == rule.rawValue && $0.scopeID == scope
          })
      else { return }
      let reason = [rule.detail, context, rule.advice].filter { !$0.isEmpty }.joined(
        separator: ". ")
      let signal = Signal(
        firing ? .trigger : valid ? .recover : .missing, severity: .warning,
        measured: value, threshold: limit, reason: reason, epoch: model.gap, evidence: evidence)
      model.safety.accept(
        signal, rule.rawValue, scope, project: id, now: now, uptime: snapshot.uptime)
    }

    let thermal = model.platform.snapshot.thermalState
    let hot = thermal == .serious || thermal == .critical
    if hot {
      hotSince = hotSince ?? snapshot.uptime
    } else {
      hotSince = nil
    }
    let age = now.timeIntervalSince(model.platform.snapshot.sampledAt ?? .distantPast)
    evaluate(
      .thermal, nil, Int64(snapshot.uptime - (hotSince ?? snapshot.uptime)), 300,
      complete: age < 120 && age >= -5 && snapshot.censusComplete
        && (!hot || snapshot.uptime - (hotSince ?? snapshot.uptime) >= 300))
    let observeIdle = ids.contains { preferences.enabled(.idle, project: $0) }
    let idleSeconds =
      observeIdle
      ? [CGEventType.keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel]
        .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min()
      : nil
    for project in snapshot.projects where ids.contains(project.id) {
      let id = project.id
      let valid = snapshot.censusComplete && project.resourceCoverage == .live
      if preferences.enabled(.idle, project: id) {
        let average = project.cpuFiveMinutePercent
        let away = DetectionRules.highCPUWhileAway(average: average, secondsSinceInput: idleSeconds)
        evaluate(
          .idle, id, away == true ? average.map { Int64($0) } : 0, 200,
          complete: away != nil && project.coverage == .live)
      }
      let starts = listeners.maximum(project: id)
      let covered = snapshot.uptime - (listenerStart ?? snapshot.uptime) >= 120
      evaluate(.restart, id, Int64(starts), 5, complete: valid && (starts >= 5 || covered))
      let groups = snapshot.duplicateServers.filter { $0.projectID == id }
      if valid, let expected = expectedServices[id],
        expected.signature != ListenerSignature.members(groups, in: snapshot)
      {
        expectedServices[id] = nil
      }
      if expectedServices[id] == nil {
        let copies = groups.map { $0.instances.count }.max() ?? 0
        let ports = Set(groups.flatMap(\.ports)).sorted()
        evaluate(.duplicate, id, Int64(copies), 2, complete: valid,
          evidence: .listeners(ports: Array(ports.prefix(24)), truncated: ports.count > 24))
      }
      let state = model.states[id]
      let cutoff = now.addingTimeInterval(-300)
      let changes = state?.changes.filter { $0.date >= cutoff && $0.date <= now } ?? []
      let files = changes.reduce(0) { $0 + $1.files }
      let growth = changes.reduce(Int64(0)) { $0 + $1.bytes }
      let coverage =
        state?.available == true && state?.diagnostics?.detailTruncated != true
        && (state?.truncated != true || (state?.changes.first?.date ?? now) <= cutoff)
      let burst = DetectionRules.fileBurst(netFiles: files, allocated: growth, complete: coverage)
      let complete = burst != nil
      guard
        burst == true
          || model.safety.active.contains(where: {
            $0.projectID == id
              && ($0.family == DetectionRule.files.rawValue
                || $0.family == DetectionRule.growth.rawValue)
          })
      else { continue }
      let free = model.volume.delta(.recent, now: now)
      let context =
        "\(files) net files. Allocation change \(Measure.bytes(growth, signed: true)). Mac free-space change \(Measure.bytes(free, signed: true)) is separate"
      evaluate(
        .files, id, Int64(files), Int64(DetectionRules.fileThreshold),
        complete: complete, context: context)
      evaluate(
        .growth, id, growth, DetectionRules.allocationThreshold,
        complete: complete, context: context)

    }
    for id in ids.sorted() {
      let archive = model.sessions.archive.filter { $0.project == id && $0.end != nil }
      let active = model.safety.active.contains {
        $0.family == DetectionRule.regression.rawValue && $0.projectID == id
      }
      guard let latest = archive.first else {
        if active { retireRegression(id, model: model) }
        continue
      }
      if !active && regressionRuns[id] == latest.id { continue }
      let result = RunComparison(latest.measurement, history: archive.map(\.measurement))
      guard result.sufficient else {
        if active { retireRegression(id, model: model) }
        continue
      }
      if regressionRuns[id] == latest.id { continue }
      regressionRuns[id] = latest.id
      let percent = result.regression?.percent ?? 0
      evaluate(
        .regression, id, Int64(clamping: Int(min(percent, 1_000_000))), 30,
        complete: true,
        context: result.contention ? "Other sessions overlapped" : "No recorded overlap")
    }
  }

  func regressionRun(project: String) -> String? { regressionRuns[project] }

  func retireRegression(_ id: String, model: Monitor) {
    model.safety.accept(
      Signal(.recover, reason: "Comparison no longer applies", recoverySeconds: 0),
      DetectionRule.regression.rawValue, id, project: id)
  }

  func anomalies() -> [[String: Any]] {
    guard let model = monitor else { return [] }
    return model.safety.active.compactMap { item in
      guard let rule = DetectionRule(rawValue: item.family),
        rule != .upload || model.agentAccess.shareTraffic,
        item.projectID == nil || model.roots.contains(where: { $0.id == item.projectID })
      else { return nil }
      var row: [String: Any] = [
        "rule": rule.rawValue, "unit": rule.unit, "interval": rule.detail,
        "action": rule.advice, "start": item.firstSeen.timeIntervalSince1970,
        "end": item.lastSeen.timeIntervalSince1970, "stale": item.stale,
        "state": item.state.rawValue,
      ]
      row["project"] = item.projectID
      if rule == .duplicate, case .listeners(let ports, let truncated) = item.evidence {
        row["observedListeningPorts"] = ports
        row["portsTruncated"] = truncated
        if let review = ServiceReview(item, model: model), review.groups.count == 1 {
          let shared = ServiceReview.sharedParent(review.groups[0]) != nil
          row["sharedParent"] = shared
          if shared { row["action"] = "These processes share a parent. Check whether one service needs all of them before stopping a worker." }
        }
      }
      if rule == .regression { row["sampleCount"] = 5 }
      if rule == .memory { row["sampleCount"] = item.reason == "Possible memory leak" ? 11 : 5 }
      row["measured"] = item.measured
      row["threshold"] = item.threshold
      return row
    }
  }

  func comparisons(session: String? = nil, baseline: String? = nil) -> [[String: Any]] {
    guard let model = monitor else { return [] }
    let history = model.sessions.archive.map(\.measurement)
    return history.filter { session == nil ? $0.end != nil : $0.id == session }.prefix(12)
      .compactMap { run in
        let project = history.filter { $0.project == run.project }
        if let baseline, baseline == run.id || !project.contains(where: { $0.id == baseline }) {
          return nil
        }
        let result = RunComparison(run, history: project, selected: baseline)
        var row: [String: Any] = [
          "project": run.project, "session": run.id, "run": run.id,
          "sampleCount": result.references.count, "required": result.required,
          "sufficient": result.sufficient, "overlap": result.contention,
          "start": run.start.timeIntervalSince1970, "baselineRuns": result.references.map(\.id),
          "excluded": result.exclusions.values.sorted().prefix(12).map { $0 },
        ]
        row["end"] = run.end?.timeIntervalSince1970
        row["reason"] = run.exclusion ?? (result.sufficient ? nil : "Insufficient history")
        row["partial"] = run.partial
        row["measurements"] = Dictionary(
          uniqueKeysWithValues: run.values.map { ($0.key.rawValue, $0.value) })
        row["baseline"] = baseline
        row["differences"] = result.differences.map { difference -> [String: Any] in
          var values: [String: Any] = [
            "metric": difference.metric.rawValue, "value": difference.value,
            "baseline": difference.baseline, "change": difference.change,
            "spread": difference.spread,
          ]
          values["percent"] = difference.percent
          return values
        }
        return row
      }
  }
}
