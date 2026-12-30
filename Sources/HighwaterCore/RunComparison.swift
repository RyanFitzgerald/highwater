import Foundation

public enum RunOutcome: String, Codable, CaseIterable, Sendable {
  case unknown, succeeded, failed, interrupted
}

public enum RunMetric: String, CaseIterable, Sendable {
  case peakBytes, durationSeconds, cpuSeconds, writtenBytes, growthBytes
}

public struct MeasuredRun: Sendable, Identifiable {
  public let id: String
  public let project: String
  public let task: String
  public let workload: String
  public let outcome: RunOutcome
  public let start: Date
  public let end: Date?
  public let partial: Bool
  public let overlaps: Int
  public let values: [RunMetric: Double]

  public init(
    id: String, project: String, task: String, workload: String, outcome: RunOutcome,
    start: Date, end: Date?, partial: Bool, overlaps: Int, peak: Int64?, cpu: Double?,
    written: Int64?, growth: Int64?
  ) {
    self.id = id
    self.project = project
    self.task = task
    self.workload = workload
    self.outcome = outcome
    self.start = start
    self.end = end
    self.partial = partial
    self.overlaps = overlaps
    var metrics = [RunMetric: Double]()
    metrics[.durationSeconds] = end?.timeIntervalSince(start)
    metrics[.peakBytes] = peak.map(Double.init)
    metrics[.cpuSeconds] = cpu
    metrics[.writtenBytes] = written.map(Double.init)
    metrics[.growthBytes] = growth.map(Double.init)
    values = metrics.filter { $0.value.isFinite && ($0.key == .growthBytes || $0.value >= 0) }
  }

  public var exclusion: String? {
    guard end != nil else { return "No recorded end" }
    switch outcome {
    case .failed: return "Failed"
    case .interrupted: return "Interrupted"
    case .unknown: return "Confirm the outcome"
    case .succeeded: break
    }
    guard !task.isEmpty else { return "No task label" }
    guard !partial, values.count == RunMetric.allCases.count, (values[.durationSeconds] ?? 0) > 0
    else { return "Incomplete measurements" }
    return nil
  }
}

public struct RunDifference: Sendable, Equatable {
  public let metric: RunMetric
  public let value: Double
  public let baseline: Double
  public let spread: Double
  public var change: Double { value - baseline }
  public var percent: Double? { baseline == 0 ? nil : change / abs(baseline) * 100 }
}

public struct RunComparison: Sendable {
  public let run: MeasuredRun
  public let references: [MeasuredRun]
  public let exclusions: [String: String]
  public let required: Int
  public let differences: [RunDifference]
  public var sufficient: Bool { references.count == required && run.exclusion == nil }
  public var contention: Bool { run.overlaps > 0 || references.contains { $0.overlaps > 0 } }

  public init(_ run: MeasuredRun, history: [MeasuredRun], selected: String? = nil) {
    self.run = run
    let count = selected == nil ? 5 : 1
    required = count
    var matches = [MeasuredRun]()
    var excluded = [String: String]()
    var seen: Set<String> = [run.id]
    for item in history.sorted(by: { ($0.start, $0.id) > ($1.start, $1.id) })
    where seen.insert(item.id).inserted && (selected == nil || selected == item.id) {
      if item.project != run.project {
        excluded[item.id] = "Different project"
      } else if let reason = item.exclusion {
        excluded[item.id] = reason
      } else if item.task != run.task {
        excluded[item.id] = "Different task label"
      } else if item.workload != run.workload {
        excluded[item.id] = "Different workload settings"
      } else if (item.end ?? .distantFuture) > run.start {
        excluded[item.id] = "Overlapping or later run"
      } else if matches.count < count {
        matches.append(item)
      } else {
        excluded[item.id] = "Older than the five most recent matches"
      }
    }
    references = matches
    exclusions = excluded
    guard matches.count == count, run.exclusion == nil else {
      differences = []
      return
    }
    differences = RunMetric.allCases.compactMap { metric in
      let values = matches.compactMap { $0.values[metric] }.sorted()
      guard let value = run.values[metric], values.count == count else { return nil }
      let median = values[count / 2]
      let deviations = values.map { abs($0 - median) }.sorted()
      return RunDifference(
        metric: metric, value: value, baseline: median, spread: deviations[count / 2])
    }
  }

  // A single comparison is informative but does not establish normal variability.
  public var regression: RunDifference? {
    guard required == 5 else { return nil }
    return differences.first {
      $0.metric == .durationSeconds && ($0.percent ?? 0) >= 30
        && $0.change > 3 * $0.spread
    }
  }
}
