import Foundation

public struct TrafficPoint: Sendable, Identifiable {
  public var id: Date { date }
  public let date: Date
  public let epoch: Int
  public let seconds: Double
  public let mac: TransferBytes
  public let apps: [String: TransferBytes]
  public let partialApps: Set<String>
}

public struct TrafficTotals: Sendable {
  public internal(set) var mac: TransferBytes?
  public internal(set) var apps = [String: TransferBytes]()
  public internal(set) var partialApps = Set<String>()
  public internal(set) var seconds = 0.0
  public internal(set) var partial = false

  mutating func add(_ point: TrafficPoint) throws {
    mac = try mac?.adding(point.mac) ?? point.mac
    seconds += point.seconds
    for (id, bytes) in point.apps {
      guard apps.count < 512 || apps[id] != nil else { partial = true; continue }
      apps[id] = try apps[id]?.adding(bytes) ?? bytes
      if point.partialApps.contains(id) { partialApps.insert(id) }
    }
  }
}

/// Only committed helper blocks enter the totals. Keep one hour of detail and
/// one local calendar day of aggregates, in memory while monitoring is enabled.
public struct TrafficHistory: Sendable {
  public private(set) var recent = [TrafficPoint]()
  public private(set) var today = TrafficTotals()
  public private(set) var day: Date?
  private var epoch = 0
  private var interrupted = false
  private var clearedAt: Date?

  mutating func clear(at date: Date) {
    self = Self()
    clearedAt = date
  }

  mutating func interrupt() {
    interrupted = true
    today.partial = true
  }

  mutating func record(_ interval: TransferInterval, at date: Date, calendar: Calendar = .current) throws {
    let start = date.addingTimeInterval(-interval.seconds)
    if let clearedAt, start < clearedAt { return }
    if let previous = recent.last {
      if date <= previous.date {
        recent.removeAll()
        today = TrafficTotals()
        interrupt()
      } else if abs(start.timeIntervalSince(previous.date)) > 1 { interrupt() }
    }
    if interrupted { epoch += 1; interrupted = false }
    let midnight = calendar.startOfDay(for: date)
    if day != midnight {
      day = midnight
      today = TrafficTotals()
    }
    let limited = interval.apps.count > 128
    let apps = limited ? Dictionary(uniqueKeysWithValues: interval.apps.sorted {
      UInt64($0.value.sentBytes) + UInt64($0.value.receivedBytes)
        > UInt64($1.value.sentBytes) + UInt64($1.value.receivedBytes)
    }.prefix(128).map { ($0.key, $0.value) }) : interval.apps
    let point = TrafficPoint(date: date, epoch: epoch, seconds: interval.seconds,
                             mac: interval.mac, apps: apps,
                             partialApps: interval.partialApps.intersection(apps.keys))
    recent.removeAll { date.timeIntervalSince($0.date) + $0.seconds > 3600 }
    if recent.count >= 300 { recent.removeFirst() }
    recent.append(point)
    if limited || interval.rejectedRows > 0 || start < midnight { today.partial = true }
    // A block crossing midnight cannot be assigned accurately to either day.
    if start >= midnight { try today.add(point) }
  }

  public func hour(ending date: Date) -> TrafficTotals {
    var result = TrafficTotals()
    for point in recent where point.date <= date && date.timeIntervalSince(point.date) + point.seconds <= 3600 {
      do { try result.add(point) } catch { result.partial = true; break }
    }
    result.partial = result.partial || result.seconds < 3599 || today.partial
    return result
  }
}

public struct HelperCost: Sendable {
  public let cpuPercent: Double
  public let footprintBytes: UInt64
  public let bytesWritten: UInt64
  public let idleWakeupsPerSecond: Double
}
