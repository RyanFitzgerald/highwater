import Foundation
import Observation
import SafetyKit

/// Keep the last valid reading on each of seven local calendar days. The journal already
/// persists these metrics once a minute and applies the app's history and removal limits.
struct StorageWeek: Sendable, Equatable {
  private(set) var days: [Date: Int64] = [:]
  private(set) var today: Date?
  private(set) var available = false

  mutating func observe(_ bytes: Int64?, at date: Date, calendar: Calendar) {
    let day = calendar.startOfDay(for: date)
    if day != today {
      let start = calendar.date(byAdding: .day, value: -6, to: day) ?? day
      days = days.filter { $0.key >= start && $0.key <= day }
      today = day
    }
    available = bytes.map { $0 >= 0 } ?? false
    if available { days[day] = bytes }
  }

  mutating func restore(_ history: [Date: Int64], calendar: Calendar) {
    guard let today, let start = calendar.date(byAdding: .day, value: -6, to: today) else { return }
    for (day, bytes) in history where day >= start && day <= today && days[day] == nil {
      days[day] = bytes
    }
  }

  var change: Int64? {
    guard available, let today, let last = days[today], let first = days.keys.min(),
      first < today, let baseline = days[first]
    else { return nil }
    return last - baseline
  }

  var coverage: String {
    if !available { return "unavailable" }
    if days.count < 2 { return "missingBaseline" }
    return days.count == 7 ? "complete" : "partial"
  }

  var summary: [String: Any] {
    var result: [String: Any] = [
      "coveredDays": days.count, "windowDays": 7, "coverage": coverage,
      "daily": days.sorted { $0.key < $1.key }.map { day, bytes in
        ["day": day.ISO8601Format(), "bytes": bytes] as [String: Any]
      },
    ]
    result["changeBytes"] = change
    return result
  }
}

@Observable @MainActor final class WeeklyStorage {
  private enum Scope: Hashable, Sendable {
    case home(String)
    case project(String)

    var id: String {
      switch self {
      case .home(let id), .project(let id): id
      }
    }
    var metric: String {
      switch self {
      case .home: "volume"
      case .project: "disk"
      }
    }
  }

  private var home: Scope?
  private var weeks = [Scope: StorageWeek]()
  @ObservationIgnored private var pending = [Scope: UUID]()
  @ObservationIgnored private var retryAfter = [Scope: Date]()
  @ObservationIgnored private var calendar = Calendar.current

  func start(_ model: Monitor) {
    clear()
    tick(model)
  }

  func tick(_ model: Monitor) {
    guard !model.demo else { return }
    let now = model.clock
    if calendar.timeZone != Calendar.current.timeZone {
      clear()
      calendar = Calendar.current
    }
    let volume = model.safety.volumes.first(where: \.home)
    if let volume, home != .home(volume.id) { home = .home(volume.id) }
    var active = Set<Scope>()
    if let home {
      active.insert(home)
      record(home, bytes: volume?.bytes, at: now, journal: model.safety.journal)
    }
    for root in model.roots.prefix(128) {
      let state = model.states[root.id]
      let scope = Scope.project(root.id)
      active.insert(scope)
      record(
        scope, bytes: state?.available == true ? state?.total : nil, at: now,
        journal: model.safety.journal)
    }
    for scope in weeks.keys where !active.contains(scope) {
      weeks[scope] = nil
      pending[scope] = nil
      retryAfter[scope] = nil
    }
  }

  private func record(_ scope: Scope, bytes: Int64?, at now: Date, journal: Journal) {
    let first = weeks[scope] == nil
    var week = weeks[scope] ?? StorageWeek()
    week.observe(bytes, at: now, calendar: calendar)
    if week != weeks[scope] { weeks[scope] = week }
    guard first || retryAfter[scope].map({ now >= $0 }) == true, let today = week.today,
      let from = calendar.date(byAdding: .day, value: -6, to: today)
    else { return }
    let token = UUID()
    pending[scope] = token
    retryAfter[scope] = now.addingTimeInterval(300)
    journal.write { [weak self, calendar] store in
      let points = try store.series(
        scopeID: scope.id, kind: scope.metric, from: from, to: now,
        limit: 2048)
      var days = [Date: Int64]()
      for point in points where point.last >= 0 {
        days[calendar.startOfDay(for: point.start)] = point.last
      }
      Task { @MainActor [days] in
        guard let self, self.pending[scope] == token else { return }
        self.pending[scope] = nil
        self.retryAfter[scope] = nil
        self.weeks[scope]?.restore(days, calendar: calendar)
      }
    }
  }

  func purge(_ id: String) {
    pending[.project(id)] = nil
    retryAfter[.project(id)] = nil
    weeks[.project(id)] = nil
  }

  func clear() {
    pending.removeAll()
    retryAfter.removeAll()
    weeks.removeAll()
    home = nil
  }

  func week(project: String?) -> StorageWeek {
    guard let scope = project.map(Scope.project) ?? home else { return StorageWeek() }
    return weeks[scope] ?? StorageWeek()
  }

  func summary(project: String?) -> [String: Any] {
    var result = week(project: project).summary
    result["metric"] = project == nil ? "homeAvailableBytes" : "allocatedBytes"
    return result
  }
}
