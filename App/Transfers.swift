import Charts
import HighwaterCore
import InvestigationKit
import ProcessKit
import SafetyKit
import SwiftUI
import TransferKit

@MainActor @Observable final class Transfers {
  private(set) var enabled = false
  private(set) var latest: TransferSnapshot?
  let monitor = TransferMonitor()
  private var generation = 0
  private(set) var thermalPause = false
  private(set) var names = [String: String]()
  func clearHistory() {
    generation += 1
    names.removeAll()
    latest = nil
    monitor.clearHistory()
  }
  static let family = "Unusual upload"
  func set(_ value: Bool, model: Monitor) async {
    guard model.active, !model.demo else { return }
    generation += 1
    let token = generation
    enabled = value
    let thermal = model.platform.snapshot.thermalState
    thermalPause = value && (thermal == .serious || thermal == .critical)
    latest = nil
    if !model.testing && !model.benchmark {
      UserDefaults.standard.set(value, forKey: "transferBeta")
    }
    if !value {
      names.removeAll()
      for root in model.roots {
        model.safety.accept(Signal(.missing), Self.family, root.id, project: root.id)
      }
    }
    if thermalPause { await monitor.sleep() }
    await monitor.setEnabled(value)
    if !thermalPause { await monitor.wake() }
    let snapshot = await monitor.snapshot()
    if generation == token { latest = snapshot }
  }
  func retry() async {
    guard enabled, latest?.coverage == .unavailable else { return }
    generation += 1
    let token = generation
    latest = nil
    await monitor.retry()
    let snapshot = await monitor.snapshot()
    if generation == token { latest = snapshot }
  }

  func update(_ tick: ProcessSnapshot, applications: ApplicationUsage, model: Monitor) async {
    guard enabled, !model.demo else { return }
    let token = generation
    let gap = model.gap
    let eligible = Set(model.roots.filter { !$0.shared }.map(\.id))
    var processes: [ProcessInstanceID: TransferProcess] = [:]
    var owners: [TransferOwner] = []
    for worker in tick.processes {
      let process = TransferProcess(
        pid: worker.id.pid, startSeconds: worker.id.startSeconds,
        startMicroseconds: worker.id.startMicroseconds, realUID: worker.realUID,
        effectiveUID: worker.effectiveUID, executableID: worker.executableID ?? "")
      processes[worker.id] = process
      guard let project = worker.projectID, eligible.contains(project),
        worker.evidence.budgetEligible, !worker.isSharedLauncher, worker.executableID != nil
      else { continue }
      owners.append(TransferOwner(process: process, projectID: project, runID: worker.runID))
    }
    // Agents are a second view of the same processes. Only use host membership.
    let members = applications.apps.flatMap { app in
      app.members.compactMap { member in
        processes[member.id].map { TransferAppMember(process: $0, appID: app.id) }
      }
    }
    await monitor.update(
      owners, members: members, uptime: tick.uptime, complete: tick.censusComplete)
    let snapshot = await monitor.snapshot()
    guard model.active, model.transfers === self, token == generation, gap == model.gap else {
      return
    }
    latest = snapshot
    if let interval = snapshot.interval {
      for app in applications.apps where interval.apps[app.id] != nil && names.count < 512 {
        names[app.id] = app.name
      }
    }
    for (id, estimate) in snapshot.runs {
      if let total = estimate.total {
        model.sessions.tracker.observeOutbound(runID: id, totalBytes: total.sentBytes)
      }
    }
    for root in model.roots where eligible.contains(root.id) {
      let id = root.id
      let signal: Signal
      if let alert = snapshot.alerts.first(where: { $0.projectID == id }) {
        signal = Signal(
          alert.recovering ? .hold : .trigger, severity: .warning, measured: alert.sentBytes,
          threshold: alert.thresholdBytes, reason: "Estimated upload in five minutes")
      } else if let estimate = snapshot.projects[id], estimate.coverage == .live,
        estimate.fiveMinutes != nil
      {
        signal = Signal(.recover)
      } else {
        signal = Signal(.missing)
      }
      model.safety.accept(signal, Self.family, id, project: id)
    }
  }
  func remove(_ id: String) {
    generation += 1
    latest = nil
    Task { await monitor.removeProject(id) }
  }
  func setThermalPause(_ pause: Bool) async {
    guard enabled, pause != thermalPause else { return }
    thermalPause = pause
    generation += 1
    let token = generation
    latest = nil
    if pause { await monitor.sleep() } else { await monitor.wake() }
    let sample = await monitor.snapshot()
    if token == generation { latest = sample }
  }
  func suspend(_ sleep: Bool) {
    guard enabled else { return }
    generation += 1
    latest = nil
    Task {
      if sleep || thermalPause { await monitor.sleep() } else { await monitor.wake() }
    }
  }
}

struct NetworkView: View {
  let model: Monitor
  @State private var showAll = false
  @State private var today = false
  @State private var appsOrder = TableOrder(column: .traffic)
  @State private var projectsOrder = TableOrder(column: .name, ascending: true)
  @State private var sessionsOrder = TableOrder(column: .received)

  private var transfers: Transfers { model.transfers }
  private var snapshot: TransferSnapshot? { transfers.latest }
  private var status: TransferCoverage {
    transfers.enabled ? snapshot?.coverage ?? .warming : .disabled
  }

  var body: some View {
    let projects = model.roots.filter { !$0.shared }
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 10) {
        Label("Transfer rate", systemImage: "network").font(.title3.bold())
        Text(status == .warming ? "Warming up" : status.rawValue.capitalized)
          .font(.callout.weight(.medium))
          .foregroundStyle(
            status == .live ? Color.activeText : status == .disabled ? .muted : .amber)
        Spacer()
        if status == .unavailable {
          Button("Retry") { Task { await transfers.retry() } }.buttonStyle(HWButton())
        }
        Toggle(
          "Monitor traffic",
          isOn: Binding(
            get: { transfers.enabled },
            set: { value in Task { await transfers.set(value, model: model) } }
          )
        ).toggleStyle(.switch).disabled(model.demo)
      }

      if let history = snapshot?.history, !history.recent.isEmpty {
        rateChart(history)
      }
      if let interval = snapshot?.interval, let date = snapshot?.observedAt {
        HStack(spacing: 20) {
          metric(
            "Received", symbol: "arrow.down.circle.fill", tint: .current,
            bytes: interval.mac.receivedBytes, seconds: interval.seconds)
          Divider()
          metric(
            "Sent", symbol: "arrow.up.circle.fill", tint: .lagoon,
            bytes: interval.mac.sentBytes, seconds: interval.seconds)
        }.fixedSize(horizontal: false, vertical: true)
        Text(
          "Average rates over \(duration(interval)) ending at \(date.formatted(date: .omitted, time: .standard))."
        )
        .font(.callout).foregroundStyle(Color.muted)
      } else if status == .disabled {
        Text(
          model.demo
            ? "Traffic monitoring is off in the demo."
            : "See traffic for this Mac and its apps, even without watched projects."
        )
      } else if status == .warming {
        HStack(spacing: 10) {
          ProgressView().controlSize(.small)
          Text("Waiting for the first sample. This usually takes 30 to 45 seconds.")
        }
      }
      if transfers.thermalPause {
        Text("Traffic monitoring paused until the Mac cools down.").foregroundStyle(Color.amber)
      }
      if let reason = snapshot?.reason {
        Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(Color.amber)
      }
      if status == .disabled {
        Text(
          "Mac totals can include other users and local traffic. Highwater keeps app totals in memory until you turn monitoring off or quit. It does not inspect content or destinations."
        )
        .font(.callout).foregroundStyle(Color.muted)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
      .panel()

    if transfers.enabled {
      if let history = snapshot?.history, !history.recent.isEmpty {
        apps(history)
      }
      if snapshot?.interval != nil {
        if !projects.isEmpty {
          VStack(alignment: .leading, spacing: 10) {
            heading("Projects", window: "Up to 5 minutes")
            columns("Project", $projectsOrder)
            let rows = projectsOrder.transfers(
              projects, name: model.title,
              bytes: { snapshot?.projects[$0.id]?.fiveMinutes },
              coverage: { snapshot?.projects[$0.id]?.coverage.rawValue })
            ForEach(rows) { root in
              let estimate = snapshot?.projects[root.id]
              row(
                estimate?.fiveMinutes,
                coverage: estimate?.coverage.rawValue.capitalized ?? "No sample"
              ) {
                FolderName(model: model, root: root)
              }
            }
            Text(
              "Only verified workers count. A warning needs 500 MiB sent in 5 continuous minutes. Partial results can omit traffic."
            )
            .font(.callout).foregroundStyle(Color.muted)
          }.fixedSize(horizontal: false, vertical: true).panel()
        }
        if let snapshot, !snapshot.runs.isEmpty {
          VStack(alignment: .leading, spacing: 10) {
            heading("Sessions", window: "Observed totals")
            columns("Session", $sessionsOrder)
            let rows = sessionsOrder.transfers(
              model.sessions.archive.filter { snapshot.runs[$0.id] != nil },
              name: \.label, bytes: { snapshot.runs[$0.id]?.total },
              coverage: { snapshot.runs[$0.id]?.totalIsPartial == true ? "Partial" : "Observed" })
            ForEach(rows) { session in
              let estimate = snapshot.runs[session.id]
              row(
                estimate?.total, coverage: estimate?.totalIsPartial == true ? "Partial" : "Observed"
              ) {
                Text(session.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(session.start, style: .time).foregroundStyle(Color.muted)
              }
            }
          }.fixedSize(horizontal: false, vertical: true).panel()
        }
      }
      VStack(alignment: .leading, spacing: 4) {
        if projects.isEmpty {
          Text("Watch a project to see its worker traffic and get upload warnings.")
        }
        Text(
          "Mac estimates use local nettop counters. They can include other users and local network traffic. Short tasks, proxies and virtual machines can hide traffic. Highwater does not inspect content or destinations."
        )
      }.font(.callout).foregroundStyle(Color.muted)
    }
  }

  private func duration(_ interval: TransferInterval) -> String {
    "\(Int(interval.seconds.rounded())) seconds"
  }

  private func metric(
    _ title: String, symbol: String, tint: Color, bytes: Int64, seconds: TimeInterval
  ) -> some View {
    let rate = Int64((Double(bytes) / seconds).rounded())
    return VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        Image(systemName: symbol).foregroundStyle(tint)
        Text(title).fontWeight(.medium)
      }
      Text(rate == 0 && bytes > 0 ? "<1 B/s" : Measure.bytes(rate) + "/s")
        .font(.system(size: 24, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
      Text(Measure.bytes(bytes) + " in this sample").font(.callout).foregroundStyle(Color.muted)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  private func rateChart(_ history: TrafficHistory) -> some View {
    let end = model.clock
    let start = end.addingTimeInterval(-3600)
    let points = history.recent.filter { $0.date >= start }
    return Chart(points) { point in
      LineMark(
        x: .value("Time", point.date),
        y: .value("Download MB/s", Double(point.mac.receivedBytes) / point.seconds / 1e6),
        series: .value("Block", "down-\(point.epoch)")
      )
      .foregroundStyle(by: .value("Direction", "Download"))
      LineMark(
        x: .value("Time", point.date),
        y: .value("Upload MB/s", Double(point.mac.sentBytes) / point.seconds / 1e6),
        series: .value("Block", "up-\(point.epoch)")
      )
      .foregroundStyle(by: .value("Direction", "Upload"))
    }.chartForegroundStyleScale(["Download": Color.current, "Upload": Color.lagoon])
      .chartXScale(domain: start...end)
      .chartXAxis {
        AxisMarks(values: .automatic(desiredCount: 6)) {
          AxisValueLabel(format: .dateTime.hour().minute())
        }
      }
      .chartYAxisLabel("MB/s").frame(height: 130)
      .accessibilityLabel("Transfer rates over the last hour")
  }

  private func apps(_ history: TrafficHistory) -> some View {
    let now = model.clock
    let totals = today ? history.today : history.hour(ending: now)
    let dayValid = !today || history.day == Calendar.current.startOfDay(for: now)
    let live = snapshot?.interval
    let apps = model.workers.applications.apps
    let rows = appsOrder.transfers(
      Array(totals.apps.keys).sorted(), name: { transfers.names[$0] ?? $0 },
      bytes: { totals.apps[$0] }, coverage: { totals.partialApps.contains($0) ? "Partial" : "Live" }
    )
    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Traffic by app").font(.title3.bold())
        Spacer()
        Segments(options: [(false, "Last hour"), (true, "Today")], selection: $today)
      }
      if dayValid, let mac = totals.mac {
        HStack {
          Text(
            "This Mac · ↓ \(Measure.bytes(mac.receivedBytes))   ↑ \(Measure.bytes(mac.sentBytes)) · \(powerDuration(totals.seconds)) observed"
          )
          .fontWeight(.medium)
          if totals.partial
            || (today && totals.seconds + 35 < now.timeIntervalSince(history.day ?? now))
          {
            Text("Partial coverage").font(.callout).foregroundStyle(Color.amber)
          }
        }
        HStack(spacing: 6) {
          SortHeader("Application", .name, $appsOrder)
          Text("Receiving").frame(width: 78, alignment: .trailing)
          Text("Sending").frame(width: 78, alignment: .trailing)
          SortHeader("Received", .received, $appsOrder, 80)
          SortHeader("Sent", .sent, $appsOrder, 72)
          Text("Trend").frame(width: 60, alignment: .trailing)
        }.font(.callout.weight(.medium)).foregroundStyle(Color.muted)
        if rows.isEmpty { Text("No app had a verified reading.").foregroundStyle(Color.muted) }
        ForEach(rows.prefix(showAll ? rows.count : 5), id: \.self) { id in
          Divider()
          appRow(id, app: apps.first { $0.id == id }, live: live, totals: totals, history: history)
        }
        if rows.count > 5 {
          Button(showAll ? "Show fewer apps" : "Show all \(rows.count) apps") {
            showAll.toggle()
          }.buttonStyle(.link).foregroundStyle(Color.activeText)
        }
        Text(
          "Only observed transfers count. Gaps and unverified processes can lower totals. * Partial app coverage. Trends show the last hour. Turning monitoring off clears this history."
        )
        .font(.callout).foregroundStyle(Color.muted)
      } else {
        Text("No complete intervals in this period.").foregroundStyle(Color.muted)
      }
    }.fixedSize(horizontal: false, vertical: true).panel()
  }

  private func appRow(
    _ id: String, app: AppUsage?, live: TransferInterval?, totals: TrafficTotals,
    history: TrafficHistory
  ) -> some View {
    let name = app?.name ?? transfers.names[id] ?? id
    let partial = totals.partialApps.contains(id)
    var missing = 0
    let rates = history.recent.compactMap { point -> Reading? in
      guard let bytes = point.apps[id], model.clock.timeIntervalSince(point.date) <= 3600 else {
        missing += 1
        return nil
      }
      let rate = (Double(bytes.receivedBytes) + Double(bytes.sentBytes)) / point.seconds
      return Reading(point.date, Int64(rate), epoch: point.epoch + missing)
    }
    return HStack(spacing: 6) {
      Button {
        model.workers.appSelection = id
        model.open(.apps)
      } label: {
        HStack(spacing: 5) {
          if let app { ApplicationIcon(app: app, side: 22) }
          Text(name).fontWeight(.medium).truncationMode(.middle)
          if partial { Text("*").accessibilityLabel("Partial coverage") }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }.buttonStyle(.plain).disabled(app == nil).help(name)
      Text(rate(live?.apps[id]?.receivedBytes, live?.seconds)).frame(
        width: 78, alignment: .trailing)
      Text(rate(live?.apps[id]?.sentBytes, live?.seconds)).frame(width: 78, alignment: .trailing)
      Text(Measure.bytes(totals.apps[id]?.receivedBytes)).frame(width: 80, alignment: .trailing)
      Text(Measure.bytes(totals.apps[id]?.sentBytes)).frame(width: 72, alignment: .trailing)
      HWSparkline(points: rates, color: .current).frame(width: 60, height: 24)
    }.monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
  }

  private func rate(_ bytes: Int64?, _ seconds: Double?) -> String {
    guard let bytes, let seconds, seconds > 0 else { return "—" }
    let speed = Int64((Double(bytes) / seconds).rounded())
    return speed == 0 && bytes > 0 ? "<1 B/s" : Measure.bytes(speed) + "/s"
  }

  private func heading(_ name: String, window: String) -> some View {
    HStack {
      Text(name).font(.title3.bold())
      Spacer()
      Text(window).font(.callout).foregroundStyle(Color.muted)
    }
  }

  private func columns(_ title: String, _ order: Binding<TableOrder>) -> some View {
    HStack(spacing: 12) {
      SortHeader(title, .name, order)
      SortHeader("Coverage", .coverage, order, 86)
      SortHeader("Received", .received, order, 96)
      SortHeader("Sent", .sent, order, 96)
    }.font(.callout.weight(.medium)).foregroundStyle(Color.muted)
  }

  @ViewBuilder private func row(
    _ bytes: TransferBytes?, coverage: String, @ViewBuilder label: () -> some View
  ) -> some View {
    Divider()
    HStack(spacing: 12) {
      label()
      Spacer(minLength: 0)
      Text(coverage).font(.callout).foregroundStyle(Color.muted).frame(
        width: 86, alignment: .trailing)
      Text(Measure.bytes(bytes?.receivedBytes)).frame(width: 96, alignment: .trailing)
      Text(Measure.bytes(bytes?.sentBytes)).frame(width: 96, alignment: .trailing)
    }.lineLimit(1).monospacedDigit()
  }
}

extension TableOrder {
  fileprivate func transfers<Row>(
    _ rows: [Row], name: (Row) -> String, bytes: (Row) -> TransferBytes?,
    coverage: (Row) -> String?
  ) -> [Row] {
    switch column {
    case .name: return sorted(rows) { name($0).lowercased() }
    case .coverage: return sorted(rows, by: coverage)
    case .received: return sorted(rows) { bytes($0)?.receivedBytes }
    case .sent: return sorted(rows) { bytes($0)?.sentBytes }
    default:
      return sorted(rows) { row in
        bytes(row).map { UInt64($0.sentBytes) + UInt64($0.receivedBytes) }
      }
    }
  }
}
