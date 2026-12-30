import Foundation

public enum Horizon: String, CaseIterable, Codable, Sendable {
  case recent = "5 min"
  case hour = "1 h"
  case mark = "Since mark"
  public var seconds: Double? {
    switch self {
    case .recent: 300
    case .hour: 3600
    case .mark: nil
    }
  }
}

public enum Measure {
  public static func bytes(_ value: Int64?, signed: Bool = false) -> String {
    guard let value else { return "—" }
    let prefix = value < 0 ? "−" : (signed && value > 0 ? "+" : "")
    var n = abs(Double(value))
    var unit = 0
    while n >= 1024 && unit < 4 {
      n /= 1024
      unit += 1
    }
    let digits = unit >= 3 && n < 100 ? (n.rounded() == n ? 0 : 1) : 0
    return prefix + String(format: "%.*f", digits, n) + " "
      + ["B", "KiB", "MiB", "GiB", "TiB"][unit]
  }

  public static func age(_ date: Date, now: Date = Date()) -> String {
    let seconds = Int(max(0, now.timeIntervalSince(date)))
    if seconds < 60 { return "\(seconds) s" }
    if seconds < 3600 { return "\(seconds / 60) min" }
    return "\(seconds / 3600) h \(seconds % 3600 / 60) min"
  }

  public static func contains(_ path: String, root: String) -> Bool {
    path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
  }

  /// The path can disappear while the menu is open. Never reveal outside the selected tree.
  public static func revealable(_ relative: String, root: URL) -> URL? {
    let base = root.standardizedFileURL
    guard base.resolvingSymlinksInPath().path == base.path else { return nil }
    var url = base.appendingPathComponent(relative).standardizedFileURL
    while contains(url.path, root: base.path) {
      var directory: ObjCBool = false
      if FileManager.default.fileExists(atPath: url.path, isDirectory: &directory),
        directory.boolValue,
        contains(url.resolvingSymlinksInPath().path, root: base.path)
      {
        return url
      }
      if url.path == base.path { break }
      url.deleteLastPathComponent()
    }
    return nil
  }
}

public struct Reading: Codable, Identifiable, Sendable, Equatable {
  public let date: Date
  public let bytes: Int64
  public let epoch: Int
  public var id: Date { date }
  public init(_ date: Date, _ bytes: Int64, epoch: Int = 0) {
    self.date = date
    self.bytes = bytes
    self.epoch = epoch
  }
}

public struct Series: Sendable, Codable {
  public private(set) var samples: [Reading] = []
  public init() {}
  public mutating func record(_ value: Int64, at now: Date, epoch: Int = 0) {
    if let previous = samples.last {
      if previous.date > now {
        samples.removeAll()
      } else if previous.date == now {
        samples.removeLast()
      } else if previous.epoch == epoch && previous.bytes == value
        && now.timeIntervalSince(previous.date) < 60
      {
        return
      }
    }
    samples.append(Reading(now, value, epoch: epoch))
    let cutoff = now.addingTimeInterval(-3600)
    if samples.count > 2, samples[1].date < cutoff {
      samples.removeFirst(max(0, (samples.firstIndex { $0.date >= cutoff } ?? samples.count) - 1))
    }
    if samples.count > 2000 { samples.removeFirst(samples.count - 2000) }
  }
  public func delta(_ range: Horizon, now: Date, mark: Int64? = nil) -> Int64? {
    guard let last = samples.last else { return nil }
    guard let seconds = range.seconds else { return mark.map { last.bytes - $0 } }
    let cutoff = now.addingTimeInterval(-seconds)
    let start =
      samples.last { $0.date <= cutoff && $0.epoch == last.epoch }
      ?? samples.first { $0.epoch == last.epoch }
    return start.map { last.bytes - $0.bytes }
  }
}
