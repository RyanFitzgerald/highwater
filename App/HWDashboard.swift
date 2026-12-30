import HighwaterCore
import ProcessKit
import SwiftUI

// Reuse the process and network snapshots. This cache owns no timers or collectors.
// Series keeps the most recent hour.
@MainActor @Observable final class HWDashboardHistory {
  private(set) var apps = Series()
  private(set) var agents = Series()
  private(set) var traffic = Series()
  private var lastSample: Date?
  private var lastTraffic: Date?
  private var trafficEpoch = 0

  func clear() {
    apps = Series()
    agents = Series()
    traffic = Series()
    lastTraffic = nil
    lastSample = nil
  }

  func record(_ model: Monitor) {
    if !model.transfers.enabled {
      if !traffic.samples.isEmpty {
        traffic = Series()
        lastTraffic = nil
      }
    } else if let rate = model.hwRates, let date = model.transfers.latest?.observedAt {
      if date != lastTraffic {
        if lastTraffic == nil || date.timeIntervalSince(lastTraffic ?? date) > 60 {
          trafficEpoch += 1
        }
        traffic.record(rate.total, at: date, epoch: trafficEpoch)
        lastTraffic = date
      }
    } else {
      if lastTraffic != nil {
        trafficEpoch += 1
        lastTraffic = nil
      }
    }
    guard let date = model.workers.last, date != lastSample else { return }
    lastSample = date
    let rows = model.workers.applications.apps
    guard !rows.isEmpty else { return }
    let members = rows.flatMap(\.members)
    if let bytes = ResourceTotal(members).bytes {
      apps.record(bytes, at: date, epoch: model.gap)
    }
    let detected = members.filter { $0.agent != nil }
    if let bytes = detected.isEmpty ? 0 : ResourceTotal(detected).bytes {
      agents.record(bytes, at: date, epoch: model.gap)
    }
  }
}

enum HWMetric: String, CaseIterable, Identifiable {
  case cpu = "CPU"
  case memory = "Memory"
  case disk = "Disk free"
  case network = "Network"
  var id: Self { self }
  var color: Color {
    switch self {
    case .cpu: .hwBlue
    case .memory: .lagoon
    case .disk: .violet
    case .network: .hwGreen
    }
  }
  var icon: String {
    switch self {
    case .cpu: "cpu"
    case .memory: "memorychip"
    case .disk: "internaldrive"
    case .network: "arrow.up.arrow.down"
    }
  }
  var page: Page {
    switch self {
    case .cpu: .processes
    case .memory: .apps
    case .disk: .storage
    case .network: .network
    }
  }
  func format(_ value: Int64) -> String {
    switch self {
    case .cpu: "\(Int((Double(value) / 100).rounded()))%"
    case .memory, .disk: Measure.bytes(value)
    case .network: Measure.bytes(value) + "/s"
    }
  }
}

extension Monitor {
  var hwRates: (down: Int64, up: Int64, total: Int64)? {
    guard transfers.enabled, let snapshot = transfers.latest, snapshot.coverage == .live,
      let interval = snapshot.interval, interval.seconds > 0
    else { return nil }
    let down = (Double(interval.mac.receivedBytes) / interval.seconds).rounded()
    let up = (Double(interval.mac.sentBytes) / interval.seconds).rounded()
    guard down >= 0, up >= 0, down + up < Double(Int64.max) else { return nil }
    return (Int64(down), Int64(up), Int64(down + up))
  }

  var hwRangeStart: Date {
    range.seconds.map { clock.addingTimeInterval(-$0) } ?? safety.mark?.at ?? clock
  }

  var hwInstalled: Int64 { demo ? 48 << 30 : Int64(ProcessInfo.processInfo.physicalMemory) }

  func hwSamples(_ metric: HWMetric) -> [Reading] {
    let points: [Reading]
    switch metric {
    case .memory, .cpu:
      if demo && scenario == .recovered {
        points = flight.history.reversed().compactMap { event in
          guard event.isPoint else { return nil }
          let value = metric == .memory ? event.memoryBytes : event.cpuPercent.map { Int64($0 * 100) }
          return value.map { Reading(event.at, $0) }
        }
      } else if demo {
        // The demo has simulated project traces, and never samples the user's Mac.
        points =
          metric == .cpu
          ? workers.cpu.samples
          : workers.memory.samples.map {
            Reading($0.date, (12 << 30) + $0.bytes * 2, epoch: $0.epoch)
          }
      } else {
        points = power.history.compactMap { point in
          let value =
            metric == .memory
            ? point.memoryBytes : point.cpuPercent.map { Int64(($0 * 100).rounded()) }
          return value.map { Reading(point.date, $0, epoch: point.epoch) }
        }
      }
    case .disk: points = volume.samples
    case .network: points = transfers.enabled ? dashboard.traffic.samples : []
    }
    let start = hwRangeStart
    return points.filter { $0.date >= start }
  }

  func hwValue(_ metric: HWMetric) -> String {
    let raw: Int64?
    switch metric {
    case .cpu:
      raw =
        demo
        ? workers.cpu.samples.last?.bytes : power.cpuPercent.map { Int64(($0 * 100).rounded()) }
    case .memory: raw = demo ? hwSamples(.memory).last?.bytes : power.memoryBytes
    case .disk: raw = capacity
    case .network:
      guard transfers.enabled else { return "Off" }
      raw = hwRates?.total
    }
    return raw.map(metric.format) ?? "—"
  }

  func hwDetail(_ metric: HWMetric) -> String {
    switch metric {
    case .cpu:
      return "\(demo ? 12 : ProcessInfo.processInfo.activeProcessorCount) cores · System total"
    case .memory:
      return Measure.bytes(hwInstalled) + " · "
        + (pressure == "No warning observed" ? "No warning" : pressure + " pressure")
    case .disk:
      guard let home = safety.volumes.first(where: \.home) else { return "Home volume" }
      let reserve =
        safety.decisions[home.id]?.reserveBytes ?? (Int64(safety.reserves[home.id] ?? 10) << 30)
      return Measure.bytes(home.totalBytes) + " · " + Measure.bytes(reserve) + " reserve"
    case .network:
      if let rate = hwRates {
        return "↓ " + Measure.bytes(rate.down) + "/s ↑ " + Measure.bytes(rate.up) + "/s"
      }
      return transfers.enabled
        ? transfers.latest?.coverage.rawValue.capitalized ?? "Waiting" : "Traffic monitoring off"
    }
  }

  func menuReading(_ mode: String) -> String? {
    switch mode {
    case "memory": hwValue(.memory)
    case "cpu": hwValue(.cpu)
    case "network": hwValue(.network)
    case "agents": String(workers.agents.live.count)
    default: nil
    }
  }
}

struct HWHealth: View {
  let model: Monitor
  var body: some View {
    let top = model.safety.top
    let waiting = top == nil && !model.demo && model.capacity == nil
    let severe = top?.severity == .critical
    let tint: Color = waiting ? .muted : top == nil ? .hwGreen : severe ? .danger : .amber
    HStack(spacing: 5) {
      Image(
        systemName: top == nil
          ? "circle.fill" : severe ? "exclamationmark.circle" : "exclamationmark.triangle"
      )
      .font(.system(size: top == nil ? 6 : 11, weight: .semibold))
      Text(waiting ? "Checking" : top == nil ? "Healthy" : severe ? "Critical" : "Warning")
        .font(.system(size: 11.5, weight: .semibold))
    }.fixedSize().foregroundStyle(tint).padding(.horizontal, 9).frame(height: 23)
      .background(tint.opacity(0.11), in: Capsule()).accessibilityElement(children: .combine)
  }
}
