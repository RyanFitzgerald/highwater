import AppKit
import Charts
import HighwaterCore
import InvestigationKit
import ProcessKit
import RunKit
import SafetyKit
import SwiftUI

extension ProcessInstanceID {
  var runIdentity: RunIdentity {
    RunIdentity(pid: pid, startSeconds: startSeconds, startMicroseconds: startMicroseconds)
  }
}
struct SessionRecord: Codable, Identifiable, Equatable, Sendable {
  let id: String
  let project: String
  let start: Date
  var end: Date?
  var peak: Int64?
  var disk: Int64?
  var count: Int
  var overlap: Int
  var partial: Bool
  var outbound: Int64?
  var inbound: Int64?
  var label: String
  // Optional fields let archives from earlier versions decode without a migration.
  var task: String?
  var workload: String?
  var outcome: RunOutcome?
  var cpuSeconds: Double?
  var writtenBytes: Int64?
  var intervals: Int?
  var checkpoints: [RunCheckpoint]?
  var progress: [RunProgress]?
  var measurement: MeasuredRun {
    MeasuredRun(
      id: id, project: project, task: task ?? "", workload: workload ?? "",
      outcome: outcome ?? .unknown, start: start, end: end, partial: partial, overlaps: overlap,
      peak: peak, cpu: cpuSeconds, written: writtenBytes, growth: disk)
  }
}

struct RunCheckpoint: Codable, Equatable, Sendable {
  let date: Date
  let memory: Int64?
  let growth: Int64?
  let cpu: Double?
  let writes: Int64?
}

@MainActor @Observable final class Sessions {
  let tracker = RunMonitor()
  private(set) var instance: UUID?
  var server: RunServer?
  var rows = [RunSummary]()
  var archive = [SessionRecord]()
  @ObservationIgnored private var counters = [String: RunCounters]()
  @discardableResult func checkpoint(runID: String, at date: Date) -> Bool {
    guard let index = archive.firstIndex(where: { $0.id == runID && $0.end == nil }),
      let row = rows.first(where: { $0.id == runID && $0.state == .running }),
      date >= row.startedAt
    else { return false }
    let run = archive[index]
    let point = RunCheckpoint(
      date: date, memory: row.memoryBytes, growth: row.diskDeltaBytes,
      cpu: run.cpuSeconds, writes: run.writtenBytes)
    archive[index].checkpoints = Array(((run.checkpoints ?? []) + [point]).suffix(16))
    save()
    return true
  }
  var preview = false
  var agent: AgentKey?
  var agentOrder = TableOrder(column: .memory)
  var selected: String? {
    didSet {
      agent = nil
      if selected != review?.run.id { review = nil }
    }
  }
  var review: ProcessReview?
  var series = [String: Series]()
  var selectedRecord: SessionRecord? { archive.first { $0.id == selected } }
  var helper: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/highwater") }
  var command: String {
    "'" + helper.path.replacingOccurrences(of: "'", with: "'\\''") + "' run -- codex"
  }
  @ObservationIgnored let writer = DispatchQueue(label: "Highwater.sessionHistory", qos: .utility)
  @ObservationIgnored var url: URL?
  @ObservationIgnored private var lastSaved = Date.distantPast
  func begin(_ model: Monitor) {
    instance = model.testing ? UUID() : nil
    let service = RunServer(monitor: tracker, instance: instance) {
      [weak self, weak model] request, project in
      guard let model, let self, model.sessions === self, self.server != nil else {
        return .unavailable
      }
      return model.agentAccess.answer(request, current: project, model: model)
    }
    do {
      try service.start()
      server = service
    } catch { model.message = "The session helper is unavailable. Monitoring continues." }
    guard !model.testing else { return }
    let path = model.support.appendingPathComponent("sessions.json")
    url = path
    if let data = try? Data(contentsOf: path),
      let records = try? JSONDecoder().decode([SessionRecord].self, from: data)
    {
      archive = records.filter { Date().timeIntervalSince($0.start) < 14 * 86400 }.map { record in
        var prior = record
        if prior.end == nil {
          prior.partial = true
          prior.outcome = .interrupted
        }
        return prior
      }
    }
  }
  func save() {
    guard let url else { return }
    writer.async { [archive] in try? JSONEncoder().encode(archive).write(to: url, options: .atomic)
    }
  }
  func set(_ projects: [Root]) {
    // proc_pidinfo reports /private/tmp even when Foundation returns /tmp.
    tracker.setProjects(
      projects.filter { !$0.shared }.compactMap { root in
        guard let path = realpath(root.path, nil) else { return nil }
        defer { free(path) }
        return RunProject(id: root.id, path: String(cString: path))
      })
    let ids = Set(projects.map(\.id))
    rows.removeAll { !ids.contains($0.projectID) }
    let before = archive.count
    archive.removeAll { !ids.contains($0.project) }
    if before != archive.count {
      let retained = Set(archive.map(\.id))
      counters = counters.filter { retained.contains($0.key) }
      series = series.filter { retained.contains($0.key) }
      save()
    }
  }
  func registrations(_ id: UUID) -> [ProcessRegistration] {
    tracker.registrations.map { row in
      let key = row.identity
      return ProcessRegistration(
        id: ProcessInstanceID(
          sessionID: id, pid: key.pid, startSeconds: key.startSeconds,
          startMicroseconds: key.startMicroseconds), projectID: row.projectID, runID: row.runID)
    }
  }
  func sample(_ snapshot: ProcessSnapshot, model: Monitor) async {
    guard tracker.hasActiveRuns || !rows.isEmpty else { return }
    let result = await Task.detached(priority: .utility) { [tracker] in
      let values = snapshot.processes.map { item in
        RunProcess(
          identity: item.id.runIdentity, parentPID: item.parentPID, name: item.name,
          projectID: item.directoryProjectID, footprintBytes: item.footprintBytes,
          shared: item.isSharedLauncher,
          protected: item.executableID == nil || item.directoryAmbiguous
            || item.evidence == .ambiguous,
          manual: item.evidence == .manual, executableID: item.executableID)
      }
      tracker.observe(
        values, complete: snapshot.censusComplete, at: snapshot.observedAt,
        confirmedExits: snapshot.confirmedExits.map(\.runIdentity))
      return tracker.summaries
    }.value
    guard model.active, model.sessions === self else { return }
    let previous = archive
    rows = result.filter { row in model.roots.contains { $0.id == row.projectID } }
    let byRun = Dictionary(
      grouping: snapshot.processes.filter { $0.runID != nil }, by: { $0.runID! })
    for row in rows {
      let known = archive.first { $0.id == row.id }
      let label = known?.label ?? (row.workers.first(where: { $0.isRoot })?.name ?? "Session")
      var updated = SessionRecord(
        id: row.id, project: row.projectID, start: row.startedAt, end: row.endedAt,
        peak: row.peakMemoryBytes, disk: row.diskDeltaBytes, count: row.observedWorkerCount,
        overlap: row.overlaps.count, partial: row.partial, outbound: row.outboundBytes,
        inbound: model.transfers.latest?.runs[row.id]?.total?.receivedBytes ?? known?.inbound,
        label: label == "Session" ? row.workers.first(where: { $0.isRoot })?.name ?? label : label)
      updated.task = known?.task
      updated.workload = known?.workload
      updated.outcome = known?.outcome
      updated.checkpoints = known?.checkpoints
      updated.progress = known?.progress
      updated.cpuSeconds = known?.cpuSeconds
      updated.writtenBytes = known?.writtenBytes
      updated.intervals = known?.intervals
      if row.state == .running {
        let samples = (byRun[row.id] ?? []).compactMap { sample -> RunCounters.Sample? in
          guard let image = sample.executableID else { return nil }
          return RunCounters.Sample(
            id: sample.id.key + image, cpu: sample.cpuPercent,
            written: sample.diskBytesWritten)
        }
        var totals = counters[row.id] ?? RunCounters()
        totals.observe(
          samples, at: snapshot.uptime, epoch: snapshot.epoch,
          complete: snapshot.censusComplete && !row.partial && samples.count == row.workers.count)
        counters[row.id] = totals
        updated.cpuSeconds = totals.cpuSeconds
        updated.writtenBytes = totals.writtenBytes
        updated.intervals = totals.intervals
        updated.partial = totals.partial
        var progress = updated.progress ?? []
        let elapsed = snapshot.observedAt.timeIntervalSince(row.startedAt)
        if progress.count >= 48 {
          progress = progress.enumerated().compactMap {
            $0.offset.isMultiple(of: 2) ? $0.element : nil
          }
        }
        progress.append(
          RunProgress(
            elapsed: elapsed, memory: row.memoryBytes,
            cpu: totals.cpuSeconds, writes: totals.writtenBytes))
        updated.progress = progress
      } else if row.endedAt != nil {
        counters[row.id] = nil
        // Survivor readings cannot change the coverage of a completed run.
        updated.partial = known?.partial ?? true
      }
      if let i = archive.firstIndex(where: { $0.id == row.id }) {
        archive[i] = updated
      } else {
        archive.append(updated)
      }
      if let bytes = row.endedAt == nil ? row.memoryBytes : row.survivorBytes {
        series[row.id, default: Series()].record(bytes, at: snapshot.observedAt, epoch: model.gap)
      }
      if row.endedAt != nil {
        if known?.end == nil, model.transfers.enabled {
          Task { [monitor = model.transfers.monitor] in await monitor.endRun(row.id) }
        }
        for change in model.safety.engine.endRun(row.id) { model.safety.save(change) }
      }
      for (issue, family) in [
        (RunIssue.workersStillRunning, "Workers still running"),
        (.memoryBudget, "Run memory budget"), (.diskBudget, "Run disk budget"),
      ] {
        let triggered = row.issues.contains(issue)
        let measured =
          issue == .workersStillRunning
          ? Int64(row.survivors.count)
          : issue == .memoryBudget ? row.memoryBytes : row.diskDeltaBytes
        let threshold = issue == .memoryBudget ? row.memoryLimitBytes : row.diskLimitBytes
        model.safety.accept(
          Signal(
            triggered ? .trigger : row.partial && !row.acknowledged ? .missing : .recover,
            severity: .warning, measured: measured,
            threshold: threshold, reason: "run"), family, row.id, project: row.projectID)
      }
    }
    archive = Array(
      archive.filter { Date().timeIntervalSince($0.start) < 14 * 86400 }.sorted {
        $0.start > $1.start
      }.prefix(512))
    if previous != archive {
      let boundariesChanged =
        previous.count != archive.count
        || zip(previous, archive).contains { pair in
          pair.0.id != pair.1.id || pair.0.end != pair.1.end
        }
      if boundariesChanged || snapshot.observedAt.timeIntervalSince(lastSaved) >= 60 {
        save()
        lastSaved = snapshot.observedAt
      }
    }
  }
  func clear() {
    tracker.clearHistory()
    rows = tracker.summaries
    let ids = Set(rows.map(\.id))
    archive.removeAll { !ids.contains($0.id) }
    for i in archive.indices {
      archive[i].outbound = nil
      archive[i].inbound = nil
    }
    series = [:]
    counters = [:]
    save()
  }
  func reviewWorker(_ identity: RunIdentity, model: Monitor) {
    guard model.sessions === self, model.active, !model.demo, !model.benchmark,
      let run = rows.first(where: { $0.workers.contains { $0.identity == identity && $0.canStop } }
      ),
      archive.contains(where: { $0.id == run.id && $0.project == run.projectID })
    else {
      model.message = "This worker is no longer available for review."
      return
    }
    selected = run.id
    // An agent proposal can only open the graceful stop sheet.
    review = ProcessReview(run: run, identity: identity)
    model.open(.sessions)
  }
  func stop() {
    review = nil
    tracker.gap()
    server?.stop()
    server = nil
    if !counters.isEmpty { save() }
    writer.sync {}
  }
  func install(_ model: Monitor) {
    do {
      _ = try RunCLI.install(from: helper)
      model.message = "Installed the link in ~/.local/bin. Shell settings did not change."
    } catch {
      model.message =
        "Could not install the link. Check folder access or an existing highwater file."
    }
  }
}

struct RunList: View {
  let model: Monitor
  var trackedOnly = false
  var body: some View {
    if let key = model.sessions.agent {
      AgentDetail(model: model, key: key).id(key)
    } else if let record = model.sessions.selectedRecord {
      SessionDetail(model: model, record: record).id(record.id)
    } else {
      if !trackedOnly { AgentTable(model: model) }
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          SettingsTitle(title: "Start a tracked session", icon: "terminal")
          Spacer()
          if model.roots.allSatisfy(\.shared) {
            Button("Add project…") { model.pick() }.buttonStyle(HWButton()).disabled(model.demo)
          }
        }
        Text(
          "Run this command in a watched project. Replace codex with your command. Budgets warn you without stopping the command."
        )
        Text(model.sessions.command).font(.system(.callout, design: .monospaced)).textSelection(
          .enabled
        ).fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading).padding(12)
          .background(Color.segment, in: RoundedRectangle(cornerRadius: 8))
        HStack {
          Button("Copy command") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(model.sessions.command, forType: .string)
          }.buttonStyle(HWButton(primary: true))
          Button("Install link in ~/.local/bin") { model.sessions.install(model) }
        }.buttonStyle(HWButton()).disabled(model.demo)
      }.frame(maxWidth: .infinity, alignment: .leading).panel()
      if !model.sessions.archive.isEmpty { Text("Tracked sessions").font(.title3.bold()) }
      ForEach(model.sessions.archive) { record in
        Button {
          model.sessions.selected = record.id
        } label: {
          HStack {
            Label(record.label, systemImage: "terminal")
            if let task = record.task { Text(task).lineLimit(1).foregroundStyle(Color.muted) }
            Text(model.roots.first { $0.id == record.project }.map(model.title) ?? "Project")
            Spacer()
            Text(record.start.formatted())
            Text(
              model.sessions.rows.first { $0.id == record.id }?.state.rawValue.capitalized
                ?? "History")
            Image(systemName: "chevron.right")
          }.contentShape(Rectangle()).panel()
        }.buttonStyle(.plain)
      }
    }
  }
}

struct SessionDetail: View {
  @Bindable var model: Monitor
  let record: SessionRecord
  @State var report: InvestigationData?
  @State var chosen: String?
  @State private var order = TableOrder(column: .memory)
  var run: RunSummary? { model.sessions.rows.first { $0.id == record.id } }
  var root: Root? { model.roots.first { $0.id == record.project } }
  var points: [Reading] { model.sessions.series[record.id]?.samples ?? [] }
  var workers: [InvestigationWorker] {
    if model.demo { return model.sampleWorkers }
    return run?.workers.map { item in
      InvestigationWorker(
        id: String(item.identity.pid), name: item.name, pid: item.identity.pid,
        memoryBytes: item.footprintBytes,
        evidence: item.ambiguous ? .ambiguous : item.isRoot ? .registered : .descendant,
        ageSeconds: Int(model.clock.timeIntervalSince1970) - Int(item.identity.startSeconds))
    } ?? []
  }
  private var sortedWorkers: [InvestigationWorker] {
    switch order.column {
    case .name: return order.sorted(workers) { $0.name.lowercased() }
    case .pid: return order.sorted(workers) { $0.pid }
    case .age: return order.sorted(workers) { $0.ageSeconds }
    default: return order.sorted(workers) { $0.memoryBytes }
    }
  }
  var body: some View {
    let list = sortedWorkers
    let survivor = record.end != nil && !list.isEmpty
    let project = root.map(model.title) ?? "Project"
    let selected = list.first { $0.id == chosen } ?? list.first
    VStack(alignment: .leading, spacing: 15) {
      if let row = model.workers.agents.live.first(where: { $0.session.runID == record.id }) {
        AgentLink(
          model: model, row: row, title: "Live agent", value: appBytes(row.session.total.bytes))
      }
      RunDetailsPanel(model: model, record: record)
      if survivor && (run?.acknowledged != true) {
        HStack(spacing: 12) {
          Image(systemName: "terminal").font(.title2).foregroundStyle(Color.amber)
          VStack(alignment: .leading, spacing: 4) {
            Text("\(list.count) workers still running").font(.system(size: 16, weight: .semibold))
              .foregroundStyle(Color.amber)
            Text(
              "\(record.label) exited \(Measure.age(record.end!,now:model.clock)) ago. Its remaining workers use \(Measure.bytes(model.demo ? 2_469_606_195:run?.survivorBytes))."
            )
          }
          Spacer()
          Button("Keep running") {
            model.sessions.tracker.keepRunning(runID: record.id)
            Task { await model.workers.sample(model, force: true) }
          }.disabled(model.demo || run?.issues.contains(.workersStillRunning) != true)
          Button("Inspect workers") { model.open(.processes) }.buttonStyle(HWButton(primary: true))
        }.buttonStyle(HWButton()).padding(18).background(
          Color.warningSurface, in: RoundedRectangle(cornerRadius: 13)
        )
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.orange.opacity(0.28)))
      }
      HStack {
        Label(project, systemImage: "folder")
        Spacer()
        Label(
          record.start.formatted(date: .omitted, time: .shortened) + " – "
            + (record.end?.formatted(date: .omitted, time: .shortened) ?? "…"), systemImage: "clock"
        )
        Spacer()
        Label("\(record.count) workers observed", systemImage: "arrow.triangle.branch")
        Spacer()
        Label(
          Measure.bytes(record.disk, signed: true) + " in project", systemImage: "internaldrive")
      }.labelStyle(MetricLabel()).padding(.vertical, 5)
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Text("Session memory").font(.system(size: 14, weight: .semibold))
          Text(Measure.bytes(record.peak) + " peak").foregroundStyle(.secondary)
          Spacer()
          if survivor {
            HStack(spacing: 6) {
              Circle().fill(Color.current).frame(width: 8, height: 8)
              Text(record.label)
              Circle().fill(Color.lagoon).frame(width: 8, height: 8).padding(.leading, 6)
              Text("Remaining workers")
            }.font(.callout).foregroundStyle(Color.muted)
          }
        }
        if !points.isEmpty {
          Chart {
            ForEach(points) { point in
              let after = point.date > (record.end ?? .distantFuture)
              let color = after ? Color.lagoon : Color.current
              AreaMark(
                x: .value("Time", point.date),
                y: .value("GiB", Double(point.bytes) / 1_073_741_824),
                series: .value("Period", "\(point.epoch)-\(after)"), stacking: .unstacked
              )
              .foregroundStyle(
                LinearGradient(
                  colors: [color.opacity(0.21), color.opacity(0.015)], startPoint: .top,
                  endPoint: .bottom)
              ).interpolationMethod(.monotone)
              LineMark(
                x: .value("Time", point.date),
                y: .value("GiB", Double(point.bytes) / 1_073_741_824),
                series: .value("Period", "\(point.epoch)-\(after)")
              ).foregroundStyle(color).interpolationMethod(.monotone)
              if point.date == points.last?.date || point.date == record.end {
                PointMark(
                  x: .value("Time", point.date),
                  y: .value("GiB", Double(point.bytes) / 1_073_741_824)
                ).foregroundStyle(color).symbolSize(36)
              }
            }
            if let exit = record.end {
              RuleMark(x: .value("Exit", exit)).lineStyle(StrokeStyle(dash: [3, 3]))
                .foregroundStyle(.secondary).annotation(position: .leading, alignment: .top) {
                  Text(record.label + " exited").font(.callout.bold()).foregroundStyle(Color.ink)
                }
            }
          }.chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 6)) {
              AxisValueLabel(format: .dateTime.hour().minute())
            }
          }
          .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
              AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
              AxisValueLabel {
                if let gib = value.as(Double.self) {
                  Text(gib == 0 ? "0" : gib.formatted() + " GiB")
                }
              }
            }
          }.chartXScale(range: .plotDimension(padding: 4)).frame(height: 141)
        } else {
          Text("No live memory series for this session.").foregroundStyle(.secondary)
        }
      }.panel()
      if !list.isEmpty {
        HStack {
          Text(survivor ? "Remaining workers" : "Process tree").font(.title3.bold())
          Spacer()
          if let run, !model.demo, !model.benchmark, model.active {
            Button(survivor ? "Review cleanup…" : "Stop session…") {
              model.sessions.review = ProcessReview(run: run)
            }.disabled(!run.workers.contains(where: \.canStop))
              .help("Review eligible workers and choose which ones to stop.")
          }
          Button("Open Activity Monitor ↗") {
            NSWorkspace.shared.open(
              URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
          }.buttonStyle(.plain).foregroundStyle(Color.current).disabled(model.demo)
        }
        VStack(spacing: 0) {
          HStack {
            SortHeader("Process", .name, $order)
            SortHeader("PID", .pid, $order, 80)
            SortHeader("Age", .age, $order, 65)
            Text("CPU · Port").frame(width: 108, alignment: .trailing)
            SortHeader("Memory", .memory, $order, 100)
            Color.clear.frame(width: 110)
          }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).frame(height: 31)
            .background(Color.tableHeading)
          ForEach(list) { worker in
            Divider()
            let live = run?.workers.first { $0.identity.pid == worker.pid }
            HStack {
              let sample = model.workers.live.first { $0.id.runIdentity == live?.identity }
              Label(
                worker.name,
                systemImage: live?.isRoot == false ? "arrow.turn.down.right" : "terminal"
              ).labelStyle(MetricLabel()).fontWeight(
                .semibold)
              Spacer()
              Text(worker.pid.map(String.init) ?? "—").frame(width: 80, alignment: .trailing)
              Text(worker.ageSeconds.map { "\($0 / 60) min" } ?? "—").frame(
                width: 65, alignment: .trailing)
              Text(
                appCPU(sample?.cpuPercent) + " · "
                  + (sample?.listeningPorts.first.map { ":\($0)" } ?? "—")
              )
              .frame(width: 108, alignment: .trailing)
              Text(Measure.bytes(worker.memoryBytes)).frame(width: 100, alignment: .trailing)
              Group {
                if let live {
                  ProcessActionButton(model: model, identity: live.identity)
                } else {
                  Button("Stop process…") {}.disabled(true)
                }
              }.frame(width: 110)
            }.padding(.horizontal, 16).frame(height: 46).background(
              selected?.id == worker.id ? Color.current.opacity(0.10) : .clear
            ).contentShape(Rectangle()).onTapGesture { chosen = worker.id }
          }
        }.panel(0)
        if let selected {
          VStack(alignment: .leading, spacing: 6) {
            Label("Why is \(selected.name) in this session?", systemImage: "arrow.triangle.branch")
              .font(.headline)
            if selected.evidence == .descendant {
              Text(
                "Highwater observed \(selected.name) as a child of a registered session in \(project)."
                  + (survivor ? " It is still running after \(record.label) exited." : "")
              ).foregroundStyle(Color.muted)
            } else {
              Text(selected.evidence.rawValue + " · " + project).foregroundStyle(Color.muted)
            }
            if let worker = run?.workers.first(where: { $0.identity.pid == selected.pid }) {
              Text("Last parent PID " + String(worker.parentPID)).font(.caption)
              if let sample = model.workers.live.first(where: {
                $0.id.runIdentity == worker.identity
              }) {
                let ports = sample.listeningPorts.map(String.init).joined(separator: ", ")
                Text(
                  "Listening ports · " + (ports.isEmpty ? "None observed" : ports)
                    + " · " + sample.resourceCoverage.rawValue
                ).font(.caption)
              }
            }
          }.frame(maxWidth: .infinity, alignment: .leading).panel()
        }
      }
      if record.overlap > 0 {
        Text(
          "\(record.overlap) other \(record.overlap == 1 ? "session" : "sessions") overlapped. Disk growth covers the project. The writer is unknown."
        )
      }
      if record.partial {
        Text("Partial coverage · Some workers or intervals could be missing.").foregroundStyle(
          .secondary)
      }
      if let sent = record.outbound {
        Text(
          "Observed transfers · " + Measure.bytes(sent) + " sent · " + Measure.bytes(record.inbound)
            + " received")
      }
      if let run {
        Text(
          "Peak project growth · \(Measure.bytes(run.peakDiskGrowthBytes,signed:true))   Memory budget · \(Measure.bytes(run.memoryLimitBytes))   Disk budget · \(Measure.bytes(run.diskLimitBytes))"
        ).font(.callout).foregroundStyle(.secondary)
      }
    }.buttonStyle(HWButton())
      .sheet(item: $model.sessions.review) { review in
        ProcessReviewSheet(model: model, review: review)
      }
      .sheet(isPresented: $model.sessions.preview) {
        ReportPreview(
          data: InvestigationData(
            start: record.start, end: model.clock,
            samples: points.map {
              InvestigationSample(
                time: $0.date, diskBytes: $0.id == points.last?.id ? record.disk : nil,
                memoryBytes: $0.bytes)
            }, workers: list, diskMetric: .change, diskLimit: run?.diskLimitBytes,
            memoryLimit: run?.memoryLimitBytes, concurrentRuns: record.overlap + 1,
            simulated: model.demo, rootExit: record.end, partial: record.partial))
      }
  }
}

private struct MetricLabel: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 8) {
      configuration.icon.foregroundStyle(Color.current)
      configuration.title.foregroundStyle(Color.ink)
    }
  }
}
