import Foundation

/// One checked listener per executable, parent, checkout and port. Multiple polls of the
/// same process are one launch. A long-lived listener breaks the restart sequence.
public struct ListenerHistory: Sendable {
  public struct Key: Hashable, Sendable {
    public let project: String
    let image: String
    let parent: String
    let port: UInt16
    public init(project: String, image: String, parent: String, port: UInt16) {
      self.project = project
      self.image = image
      self.parent = parent
      self.port = port
    }
  }
  private struct Start: Sendable {
    let instance: String
    let time: Double
  }
  private var history = [Key: [Start]]()
  public init() {}

  public mutating func expire(at now: Double, projects: Set<String>) {
    history = history.filter { projects.contains($0.key.project) }
      .mapValues { $0.filter { (0...120).contains(now - $0.time) } }.filter { !$0.value.isEmpty }
  }

  public mutating func observe(_ key: Key, instance: String, age: Double, at now: Double) -> Int {
    guard key.port > 0, !key.image.isEmpty, !key.parent.isEmpty, (0...120).contains(age)
    else {
      history[key] = nil
      return 0
    }
    var starts = (history[key] ?? []).filter { (0...120).contains(now - $0.time) }
    if !starts.contains(where: { $0.instance == instance }) {
      starts.append(Start(instance: instance, time: now - age))
    }
    history[key] = Array(starts.suffix(32))
    return starts.count
  }

  public func maximum(project: String) -> Int {
    history.filter { $0.key.project == project }.values.map(\.count).max() ?? 0
  }
}

public enum DetectionRules {
  public static let fileThreshold = 1000
  public static let allocationThreshold: Int64 = 1 << 30

  /// Only signed project totals may trigger a warning. A volume loss or a folder move
  /// alone cannot show that the project allocated space.
  public static func fileBurst(netFiles: Int, allocated: Int64, complete: Bool) -> Bool? {
    guard complete else { return nil }
    return netFiles >= fileThreshold || allocated >= allocationThreshold
  }

  public static func highCPUWhileAway(average: Double?, secondsSinceInput: Double?) -> Bool? {
    guard let average, average.isFinite, let secondsSinceInput, secondsSinceInput.isFinite,
      secondsSinceInput >= 0
    else { return nil }
    return average >= 200 && secondsSinceInput >= 300
  }
}

/// CPU percentages cover the preceding interval. Write counters are cumulative and
/// belong to a specific process instance and executable image.
public struct RunCounters: Sendable {
  public struct Sample: Sendable {
    let id: String
    let cpu: Double?
    let written: UInt64?
    public init(id: String, cpu: Double?, written: UInt64?) {
      self.id = id
      self.cpu = cpu
      self.written = written
    }
  }
  private var previous = [String: UInt64?]()
  private var last: Double?
  private var epoch: UInt64?
  public private(set) var cpuSeconds: Double?
  public private(set) var writtenBytes: Int64?
  public private(set) var partial = false
  public private(set) var intervals = 0
  public init() {}

  public mutating func observe(
    _ samples: [Sample], at uptime: Double, epoch: UInt64, complete: Bool
  ) {
    let unique = Dictionary(samples.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    defer {
      previous = unique.mapValues(\.written)
      last = uptime
      self.epoch = epoch
    }
    if !complete || unique.isEmpty {
      partial = true
      return
    }
    guard let last else { return }
    let elapsed = uptime - last
    guard self.epoch == epoch, elapsed > 0, elapsed <= 25 else {
      partial = true
      return
    }
    var observed = false
    for sample in unique.values where previous.keys.contains(sample.id) {
      guard let cpu = sample.cpu, cpu.isFinite, cpu >= 0,
        let old = previous[sample.id] ?? nil, let new = sample.written,
        new >= old, let diff = Int64(exactly: new - old),
        diff <= Int64.max - (writtenBytes ?? 0)
      else {
        partial = true
        continue
      }
      writtenBytes = (writtenBytes ?? 0) + diff
      cpuSeconds = (cpuSeconds ?? 0) + cpu * elapsed / 100
      observed = true
    }
    if observed { intervals += 1 } else { partial = true }
  }
}
