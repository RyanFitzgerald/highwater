import AppKit
import Charts
import HighwaterCore
import InvestigationKit
import ProcessKit
import SafetyKit
import SwiftUI

extension Monitor {
  var beginning: Date {
    range == .mark ? safety.mark?.at ?? clock : clock.addingTimeInterval(-(range.seconds ?? 300))
  }
  func workerDetails(_ id: String) -> [InvestigationWorker] {
    if demo { return id == "demo0" ? sampleWorkers : [] }
    return workers.owned.filter { $0.projectID == id }.prefix(128).map { process in
      let evidence: AssignmentEvidence =
        switch process.evidence {
        case .directory: .directory
        case .descendant: .descendant
        case .manual: .manual
        case .registered: .registered
        case .likely: .likely
        case .ambiguous: .ambiguous
        default: .unknown
        }
      return InvestigationWorker(
        id: process.id.key, name: process.name, pid: process.id.pid,
        memoryBytes: process.footprintBytes, cpuPercent: process.cpuPercent, evidence: evidence,
        ageSeconds: Int(clock.timeIntervalSince1970) - Int(process.id.startSeconds),
        initialBytes: process.minuteLows.first)
    }
  }
  func investigate(_ root: Root, incident: Incident? = nil, past: [InvestigationSample] = [])
    -> InvestigationData
  {
    let state = states[root.id]
    let end = incident?.resolvedAt ?? clock
    let start = incident?.firstSeen.addingTimeInterval(-300) ?? beginning
    let detail = state?.changes.filter { $0.date >= start && $0.date <= end } ?? []
    func summarize(_ entries: [FolderDelta]) -> [InvestigationFolder] {
      var totals = [String: Int64]()
      for item in entries { totals[item.id, default: 0] += item.bytes }
      return totals.filter { $0.value != 0 }.map {
        InvestigationFolder(
          relativePath: $0.key.isEmpty ? "Project root" : $0.key, deltaBytes: $0.value)
      }.sorted { $0.deltaBytes > $1.deltaBytes }
    }
    let disk = state?.history.samples ?? []
    let ram = state?.memory.samples ?? []
    let workers = incident?.resolvedAt == nil ? workerDetails(root.id) : []
    let dates = Set((disk + ram).map(\.date).filter { $0 >= start && $0 <= end }).sorted().suffix(
      600)
    var points = past
    var previous: Date = start
    var di: Int?
    var mi: Int?
    for date in dates {
      let d = disk.last { $0.date <= date }
      let m = ram.last { $0.date <= date && date.timeIntervalSince($0.date) <= 65 }
      let bucket = detail.filter { $0.date > previous && $0.date <= date }
      let point = InvestigationSample(
        time: date, diskBytes: d?.bytes, memoryBytes: m?.bytes, folders: summarize(bucket),
        workers: date == dates.last ? workers : [], diskGap: di != nil && di != d?.epoch,
        memoryGap: mi != nil && mi != m?.epoch)
      points.append(point)
      previous = date
      di = d?.epoch
      mi = m?.epoch
    }
    return InvestigationData(
      start: start, end: end, samples: points, folders: summarize(detail), workers: workers,
      diskLimit: root.diskLimit ?? root.growthLimit ?? (2 << 30), memoryLimit: root.memoryLimit,
      concurrentRuns: demo
        ? 2
        : sessions.archive.filter {
          $0.project == root.id && $0.start <= end && ($0.end ?? end) >= start
        }.count, simulated: demo,
      partial: state?.available != true || start < (disk.first?.date ?? end)
        || incident?.stale == true)
  }
  func launchDemo() {
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    config.arguments = ["--demo"]
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
  }
  private func clearActivity() {
    reclaim.cancel()
    reclaim.scan = nil
    reclaim.kept.removeAll()
    detection.reset()
    dashboard.clear()
    power.clear()
    transfers.clearHistory()
    flight.clear()
    weekly.clear()
    agentAccess.clearHistory()
  }
  func clearHistory() {
    guard !demo else { return }
    storageAnalysis.clear()
    clearActivity()
    sessions.clear()
    workers.agents = AgentActivity()
    safety.journal.write { try $0.clearHistory() }
    safety.records = safety.active
    safety.mark = nil
    for item in safety.active { safety.save(item) }
    range = .recent
    workers.checkpoint()
    workers.memory = Series()
    workers.cpu = Series()
    workers.peak = nil
    volume = Series()
    safety.available = [:]
    for id in states.keys {
      states[id]?.changes = []
      states[id]?.largeFiles = []
      states[id]?.history = Series()
      states[id]?.memory = Series()
      if let value = states[id]?.total { states[id]?.history.record(value, at: clock, epoch: gap) }
    }
  }
  static func removeSupportFiles(in support: URL) -> Bool {
    var removed = true
    for file in [
      "agent-history.json", "sessions.json", "roots.json", "history.sqlite", "history.sqlite-shm",
      "history.sqlite-wal",
      "index.sqlite",
      "index.sqlite-wal", "index.sqlite-shm",
    ] {
      let url = support.appendingPathComponent(file)
      if FileManager.default.fileExists(atPath: url.path) {
        do { try FileManager.default.removeItem(at: url) } catch {
          removed = false
        }
      }
    }
    return removed
  }

  func reset() async {
    guard !demo else { return }
    guard !benchmark, await platform.reset() else {
      message = "Reset stopped. Check Launch at Login and Dock settings, then try again."
      platform.start()
      return
    }
    clearActivity()
    detection.reset(resetPreferences: true)
    agentAccess.plan = ResourcePlan()
    shutdown()
    await transfers.monitor.shutdown()
    transfers = Transfers()
    sessions = Sessions()
    if let disk { await withCheckedContinuation { c in disk.reset { c.resume() } } }
    disk = nil
    if let bundle = Bundle.main.bundleIdentifier {
      UserDefaults.standard.removePersistentDomain(forName: bundle)
    }
    if !Self.removeSupportFiles(in: support) {
      message = "The reset could not remove all Highwater data."
    }
    roots = []
    states = [:]
    safety = Safety()
    workers = Workers()
    volume = Series()
    selection = nil
    page = .overview
    range = .recent
    lastVolume = nil
    lastTick = nil
    capacity = nil
    pressure = "No warning observed"
    gap += 1
    start()
  }
}

struct InvestigationPanel: View {
  let model: Monitor
  let root: Root
  var item: Incident?
  @State var past: [InvestigationSample] = []
  @State var report: InvestigationData?
  var body: some View {
    let data = model.investigate(root, incident: item, past: past)
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text(model.title(root)).font(.headline)
        Spacer()
        Button {
          report = data
        } label: {
          Label("Copy for Codex", systemImage: "doc.on.doc")
        }.buttonStyle(.borderedProminent)
      }
      if model.demo || item?.resolvedAt != nil {
        InvestigationView(data: data)
      } else {
        InvestigationView(data: data, onReveal: { model.reveal(root, path: $0.relativePath) })
      }
    }
    .sheet(isPresented: Binding(get: { report != nil }, set: { if !$0 { report = nil } })) {
      if let report { ReportPreview(data: report) }
    }
    .task(id: "\(root.id)-\(item?.id ?? model.range.rawValue)") {
      past = []
      guard !model.demo else { return }
      let start = data.start
      let end = data.end
      let id = root.id
      let result = await withCheckedContinuation {
        (continuation: CheckedContinuation<[InvestigationSample], Never>) in
        model.safety.journal.query(id: id, start: start, end: end) {
          continuation.resume(returning: $0)
        }
      }
      if !Task.isCancelled { past = result.filter { $0.time < (data.samples.first?.time ?? end) } }
    }
  }
}

struct Forecast: View {
  let model: Monitor
  let item: Incident
  @State var report: InvestigationData?
  var body: some View {
    let points = (model.safety.available[item.scopeID]?.samples ?? []).filter {
      $0.date >= item.firstSeen.addingTimeInterval(-900)
        && $0.date <= (item.resolvedAt ?? model.clock)
    }
    let decision = item.isActive && !item.stale ? model.safety.decisions[item.scopeID] : nil
    let reserve = decision?.reserveBytes ?? item.threshold
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Available space · GiB").font(.headline)
        Text(model.safety.volumes.first { $0.id == item.scopeID }?.name ?? "Volume")
          .foregroundStyle(.secondary)
        Spacer()
        Button("Copy for Codex") {
          report = InvestigationData(
            start: points.first?.date ?? item.firstSeen, end: item.resolvedAt ?? model.clock,
            samples: points.map { InvestigationSample(time: $0.date, diskBytes: $0.bytes) },
            folders: model.roots.flatMap { root in
              model.folders(root).prefix(3).map {
                InvestigationFolder(relativePath: $0.id, deltaBytes: $0.bytes)
              }
            }, diskMetric: .available, diskLimit: reserve, simulated: model.demo,
            partial: item.stale || points.isEmpty)
        }.buttonStyle(HWButton(primary: true))
      }
      if points.count > 1 {
        Chart {
          ForEach(points) { p in
            AreaMark(
              x: .value("Time", p.date), y: .value("GiB", Double(p.bytes) / 1_073_741_824),
              series: .value("Period", String(p.epoch)), stacking: .unstacked
            )
            .foregroundStyle(
              LinearGradient(
                colors: [Color.current.opacity(0.22), Color.current.opacity(0.01)],
                startPoint: .top, endPoint: .bottom))
            LineMark(
              x: .value("Time", p.date), y: .value("GiB", Double(p.bytes) / 1_073_741_824),
              series: .value("Period", String(p.epoch))
            ).foregroundStyle(Color.current)
          }
          if let last = points.last {
            PointMark(
              x: .value("Time", last.date), y: .value("GiB", Double(last.bytes) / 1_073_741_824)
            )
            .foregroundStyle(Color.current).symbolSize(58)
            .annotation(
              position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)
            ) {
              Text(Measure.bytes(last.bytes) + (item.isActive && !item.stale ? " now" : "")).font(
                .caption.bold()
              ).padding(.horizontal, 12).padding(.vertical, 5).foregroundStyle(.white).background(
                Color.current, in: RoundedRectangle(cornerRadius: 6))
            }
          }
          if let reserve {
            RuleMark(y: .value("Reserve", Double(reserve) / 1_073_741_824)).lineStyle(
              StrokeStyle(dash: [5, 4])
            ).foregroundStyle(.orange).annotation(position: .top, alignment: .leading) {
              Text(Measure.bytes(reserve) + " reserve").font(.caption)
            }
            if let minutes = decision?.minutesToReserve, let latest = points.last, minutes <= 60 {
              ForEach([latest, Reading(latest.date.addingTimeInterval(minutes * 60), reserve)]) {
                p in
                LineMark(
                  x: .value("Forecast", p.date), y: .value("GiB", Double(p.bytes) / 1_073_741_824),
                  series: .value("Period", "Estimate")
                ).lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 4])).foregroundStyle(Color.current)
              }
            }
          }
        }.chartYAxis {
          AxisMarks(position: .leading) { _ in
            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
            AxisValueLabel()
          }
        }.chartXAxis {
          AxisMarks(values: .automatic(desiredCount: 6)) {
            AxisValueLabel(format: .dateTime.hour().minute(), collisionResolution: .greedy)
          }
        }.chartYScale(range: .plotDimension(startPadding: 0, endPadding: 24)).frame(height: 160)
        if decision?.minutesToReserve != nil {
          Text("The dashed blue line is an estimate at the recent rate of loss.").font(.caption)
            .foregroundStyle(.secondary)
        }
      } else {
        Text("There are too few measurements for a trend.")
      }
    }.panel().sheet(isPresented: Binding(get: { report != nil }, set: { if !$0 { report = nil } }))
    { if let report { ReportPreview(data: report) } }
  }
}

struct PrivacyControls: View {
  let model: Monitor
  @State var confirm = false
  @State var resetting = false
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      SettingsTitle(title: "Local history", icon: "clock.arrow.circlepath")
      Text(
        "Minute samples stay for 24 hours. Summaries stay for 7 days and incidents for 14 days. Folder monitoring reads metadata only."
      )
      Divider()
      LabeledContent("History size", value: Measure.bytes(model.safety.usage)).labeledContentStyle(
        DetailRowStyle())
      Divider()
      HStack {
        Button("Clear history…") {
          resetting = false
          confirm = true
        }
        Button("Reset Highwater…") {
          resetting = true
          confirm = true
        }
      }.buttonStyle(HWButton())
    }.frame(maxWidth: .infinity, alignment: .leading).panel().disabled(model.demo)
      .alert(resetting ? "Reset Highwater?" : "Clear history?", isPresented: $confirm) {
        Button(resetting ? "Reset" : "Clear", role: .destructive) {
          if resetting { Task { await model.reset() } } else { model.clearHistory() }
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text(
          resetting
            ? "Remove all watches, settings and local data. Your project files will stay in place."
            : "Keep settings, active alerts and the current index. Remove past readings and the checkpoint."
        )
      }
  }
}
extension Journal {
  func query(
    id: String, start: Date, end: Date,
    completion: @escaping @Sendable ([InvestigationSample]) -> Void
  ) {
    queue.async {
      guard let store = self.store else {
        completion([])
        return
      }
      do {
        let disk = try store.series(scopeID: id, kind: "disk", from: start, to: end)
        let memory = try store.series(scopeID: id, kind: "memory", from: start, to: end)
        let d = Dictionary(grouping: disk, by: pullTime)
        let m = Dictionary(grouping: memory, by: pullTime)
        let times = Set(d.keys).union(m.keys).sorted()
        var previous: MetricBucket?
        completion(
          times.map { date in
            let row = d[date]?.last
            let ram = m[date]?.last
            let gap =
              previous.map {
                date.timeIntervalSince($0.start) > Double($0.resolutionSeconds) + 1
                  || $0.epoch != row?.epoch
              } ?? false
            previous = row
            return InvestigationSample(
              time: date, diskBytes: row?.last, memoryBytes: ram?.last,
              diskGap: gap || row?.coverage != .live, memoryGap: gap || ram?.coverage != .live)
          })
      } catch { completion([]) }
    }
  }
}
private func pullTime(_ row: MetricBucket) -> Date { row.start }

struct FolderChanges: View {
  @State private var order = TableOrder(column: .change)
  let model: Monitor
  struct Entry: Identifiable {
    let root: Root
    let delta: FolderDelta
    var id: String { root.id + "/" + delta.id }
  }
  var entries: [Entry] {
    let rows = model.roots.flatMap { root in
      model.folders(root).map { Entry(root: root, delta: $0) }
    }
    switch order.column {
    case .name:
      return order.sorted(rows) { (model.title($0.root) + "/" + $0.delta.id).lowercased() }
    case .disk: return order.sorted(rows) { $0.delta.direct }
    default: return order.sorted(rows) { $0.delta.bytes }
    }
  }
  var body: some View {
    let rows = Array(entries.prefix(5))
    let maximum = max(1, rows.map { abs(Double($0.delta.bytes)) }.max() ?? 1)
    HStack {
      Text("Folder changes").font(.system(size: 16, weight: .semibold))
      Text(model.beginning, style: .time).foregroundStyle(.secondary)
      Text("–").foregroundStyle(.secondary)
      Text(model.clock, style: .time).foregroundStyle(.secondary)
    }
    if rows.isEmpty {
      Text("No measured folder changes in this interval. The cause of the loss is unknown.")
        .foregroundStyle(.secondary)
    } else {
      VStack(spacing: 0) {
        HStack {
          SortHeader("Folder", .name, $order)
          SortHeader("Direct size", .disk, $order, 110)
          SortHeader("Disk change", .change, $order, 105)
          Color.clear.frame(width: 20)
        }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, 16).frame(height: 30)
          .background(Color.primary.opacity(0.035))
        ForEach(rows) { entry in
          Divider()
          HStack {
            FolderName(model: model, root: entry.root)
            if !entry.delta.id.isEmpty {
              Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
              Text(entry.delta.id.replacingOccurrences(of: "/", with: " › ")).fontWeight(.medium)
                .lineLimit(1).truncationMode(.middle).help(entry.delta.id)
            }
            Spacer(minLength: 8)
            let fraction = abs(Double(entry.delta.bytes)) / maximum
            ZStack(alignment: .leading) {
              Capsule().fill(Color.primary.opacity(0.09))
              Capsule().fill(entry.delta.bytes > 0 ? Color.current : Color.lagoon).frame(
                width: max(2, 146 * fraction))
            }.frame(width: 146, height: 6)
            Text(Measure.bytes(entry.delta.direct)).frame(width: 110, alignment: .trailing)
            Text(Measure.bytes(entry.delta.bytes, signed: true)).fontWeight(.semibold).frame(
              width: 105, alignment: .trailing)
            Button {
              model.reveal(entry.root, path: entry.delta.id)
            } label: {
              Image(systemName: "arrow.up.right.square").frame(width: 20)
            }.buttonStyle(.plain).disabled(model.demo).help("Reveal in Finder")
          }.padding(.horizontal, 16).frame(height: 40)
        }
      }.panel(0)
      Label(
        "Folder growth and available space are separate measurements. The writer is unknown.",
        systemImage: "terminal"
      ).font(.callout).foregroundStyle(.secondary)
    }
  }
}
