import AppKit
import Charts
import HighwaterCore
import RunKit
import SafetyKit
import SwiftUI

extension HistoryEvent {
  var caption: String {
    switch kind {
    case .reading, .window, .summary: "Resource reading"
    case .processObserved: "Process first observed"
    case .exitObserved: "Process exit observed"
    case .footprint: "Memory change"
    case .projectGrowth: "Project size change"
    case .runStarted: "Tracked run started"
    case .runEnded: "Tracked run finished"
    case .remainingWorkers: "\(workers ?? 0) workers still running"
    case .pressure: "Memory pressure · " + (pressure.map { String(describing: $0) } ?? "Unknown")
    case .swap: "Swap changed"
    case .volumeLoss: "Disk space decreased"
    case .alert:
      detectionRule ?? (family == .pressure
        ? "High memory pressure" : (family?.rawValue.capitalized ?? "System") + " alert")
    case .recovery:
      family == .pressure ? "Memory pressure normal"
        : (detectionRule ?? family?.rawValue.capitalized ?? "System")
          + (markedExpected == true ? " marked as expected" : " recovered")
    case .mark: "Mark set"
    case .gap: "Collection gap"
    case .sleep: "Mac asleep"
    }
  }
  var tint: Color {
    switch kind {
    case .alert, .remainingWorkers, .gap: .amber
    case .recovery, .runEnded: .hwGreen
    case .sleep, .exitObserved: .muted
    default: .current
    }
  }
}

extension Date {
  fileprivate var flightTime: String { formatted(date: .omitted, time: .shortened) }
}

private enum FlightMetric: String {
  case memory = "Memory"
  case cpu = "CPU"
  case disk = "Disk"
  var title: String { self == .disk ? "Disk available" : rawValue + " use" }
  var tint: Color { self == .memory ? .lagoon : (self == .disk ? .violet : .current) }
  func value(_ point: HistoryEvent) -> Double? {
    switch self {
    case .memory: point.memoryBytes.map { Double($0) / 1_073_741_824 }
    case .disk: point.availableBytes.map { Double($0) / 1_073_741_824 }
    case .cpu: point.cpuPercent
    }
  }
  func display(_ point: HistoryEvent) -> String {
    if self == .cpu { return percent(point.cpuPercent) }
    return Measure.bytes(self == .disk ? point.availableBytes : point.memoryBytes)
  }
}

private struct FlightChart: View {
  let events: [HistoryEvent]
  let interval: ClosedRange<Date>
  let metric: FlightMetric
  @Binding var cursor: Date?
  var compact = false
  private struct Point: Identifiable {
    let event: HistoryEvent
    let value: Double
    let group: Int
    var id: UUID { event.id }
  }
  private var points: [Point] {
    var series = 0
    var result = [Point]()
    for event in events.reversed() {
      if event.isGap { series += 1 }
      guard event.isPoint else { continue }
      guard let value = metric.value(event) else {
        series += 1
        continue
      }
      if let last = result.last, event.at.timeIntervalSince(last.event.at) > 95 { series += 1 }
      result.append(Point(event: event, value: value, group: series))
    }
    return result
  }
  var body: some View {
    let data = points
    let peak = data.max { $0.value < $1.value }
    let focus =
      cursor.flatMap { time in
        data.min {
          abs($0.event.at.timeIntervalSince(time)) < abs($1.event.at.timeIntervalSince(time))
        }
      } ?? peak
    let gap = events.first { event in
      guard let cursor, event.isGap else { return false }
      return cursor >= (event.startedAt ?? event.at.addingTimeInterval(-5)) && cursor <= event.at
    }
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(metric.title).font(.headline)
        Spacer()
        if let gap {
          Label(gap.caption, systemImage: "pause.circle").foregroundStyle(Color.amber)
        } else if let focus {
          Text((cursor == nil ? "Peak " : "") + metric.display(focus.event)).fontWeight(.semibold)
          Text(focus.event.at.flightTime).foregroundStyle(Color.muted)
        }
      }
      if data.isEmpty {
        Text("No readings in this interval").foregroundStyle(Color.muted)
          .frame(maxWidth: .infinity, minHeight: compact ? 70 : 130)
      } else {
        Chart {
          ForEach(data) { point in
            AreaMark(
              x: .value("Time", point.event.at), y: .value(metric.title, point.value),
              series: .value("Interval", point.group), stacking: .unstacked
            )
            .foregroundStyle(
              LinearGradient(
                colors: [metric.tint.opacity(0.21), metric.tint.opacity(0.01)],
                startPoint: .top, endPoint: .bottom))
            LineMark(
              x: .value("Time", point.event.at), y: .value(metric.title, point.value),
              series: .value("Interval", point.group)
            ).foregroundStyle(metric.tint)
            PointMark(x: .value("Time", point.event.at), y: .value(metric.title, point.value))
              .foregroundStyle(metric.tint).symbolSize(6)
          }
          if let focus, gap == nil {
            PointMark(x: .value("Selected", focus.event.at), y: .value(metric.title, focus.value))
              .foregroundStyle(metric.tint).symbolSize(44)
          }
          if let time = cursor ?? peak?.event.at {
            RuleMark(x: .value("Selection", time)).lineStyle(StrokeStyle(dash: [4, 3]))
              .foregroundStyle(Color.muted)
          }
        }.chartXScale(domain: interval).chartXSelection(value: $cursor)
          .chartXAxis {
            if compact {
              let start = interval.lowerBound
              let end = interval.upperBound
              let middle = start.addingTimeInterval(end.timeIntervalSince(start) / 2)
              AxisMarks(values: [start, middle, end]) { value in
                AxisValueLabel(
                  format: .dateTime.hour().minute(), centered: false,
                  anchor: value.index == 0 ? .topLeading : value.index == 2 ? .topTrailing : .top)
              }
            } else {
              AxisMarks(values: .automatic(desiredCount: 5)) {
                AxisValueLabel(format: .dateTime.hour().minute())
              }
            }
          }
          .chartYAxisLabel(metric == .cpu ? "%" : "GiB")
          .frame(height: compact ? 108 : 157)
      }
    }
  }
}

private enum FlightRange: String, CaseIterable {
  case live = "Live"
  case hour = "Last hour"
  case mark = "Since mark"
  case past = "Historical"
}

enum FlightFilter: String, CaseIterable {
  case highlights = "Highlights"
  case alerts = "Incidents"
  case all = "All events"

  func includes(_ event: HistoryEvent) -> Bool {
    guard !event.isPoint else { return false }
    switch self {
    case .highlights: return ![.processObserved, .exitObserved, .footprint].contains(event.kind)
    case .alerts: return event.kind == .alert || event.kind == .recovery
    case .all: return true
    }
  }
}

struct FlightSelection {
  var cursor: Date?
  var selected: UUID?

  mutating func selectNearest(in events: [HistoryEvent]) {
    guard let cursor else { return }
    if events.contains(where: { $0.id == selected && $0.at == cursor }) { return }
    selected =
      events.min {
        abs($0.at.timeIntervalSince(cursor)) < abs($1.at.timeIntervalSince(cursor))
      }?.id
  }

  mutating func inspect(_ alert: HistoryEvent?) {
    cursor = alert?.peakAt
    selected = alert?.id
  }
}

struct FlightTimeline: View {
  let model: Monitor
  @State private var range = FlightRange.hour
  @State private var metric = FlightMetric.memory
  @State private var pastEnd = Date()
  @State private var selection = FlightSelection()
  @State private var truncated = false
  @State private var past = [HistoryEvent]()
  @State private var limit = 5
  @State private var filter = FlightFilter.highlights
  @State private var preview: HistoryEvent?

  private var incident: Incident? { model.safety.records.first { $0.id == model.safety.selected } }
  private var interval: ClosedRange<Date> {
    if let incident {
      let start = incident.firstSeen.addingTimeInterval(-300)
      return
        start...max(incident.firstSeen, (incident.resolvedAt ?? model.clock).addingTimeInterval(60))
    }
    let end = range == .past ? pastEnd : model.clock
    let start = range == .mark ? model.safety.mark?.at : nil
    return min(
      start ?? end.addingTimeInterval(range == .live ? -300 : -3600), end.addingTimeInterval(-1))...end
  }

  private var entries: [HistoryEvent] {
    let bounds = interval
    var rows = model.flight.history.filter { bounds.contains($0.at) }
    var known = Set(rows.map(\.id))
    for event in past where bounds.contains(event.at) && known.insert(event.id).inserted {
      rows.append(event)
    }
    for item in model.safety.records where bounds.contains(item.firstSeen) {
      let token = HistoryEvent.token(item.id)
      guard known.insert(token).inserted else { continue }
      var event = HistoryEvent(
        .alert, at: item.firstSeen, id: token,
        project: item.projectID.flatMap(UUID.init(uuidString:)), coverage: .partial)
      event.startedAt = item.firstSeen
      event.recoveredAt = item.resolvedAt
      rows.append(event)
    }
    if model.demo && model.scenario != .recovered {
      for sample in model.workers.memory.samples where bounds.contains(sample.date) {
        var event = HistoryEvent(.reading, at: sample.date, coverage: .partial)
        event.memoryBytes = sample.bytes
        event.cpuPercent = model.workers.cpu.samples.first { $0.date == sample.date }.map {
          Double($0.bytes) / 100
        }
        event.availableBytes = model.volume.samples.first { $0.date == sample.date }?.bytes
        rows.append(event)
      }
    }
    return rows.sorted { $0.at > $1.at }
  }

  private func match(_ event: HistoryEvent) -> Incident? {
    let key = event.kind == .recovery ? event.subject : event.id
    guard event.kind == .alert || event.kind == .recovery else { return nil }
    return model.safety.records.first { HistoryEvent.token($0.id) == key }
  }

  private func caption(_ event: HistoryEvent) -> String {
    guard let item = match(event), item.family != "pressure" else { return event.caption }
    if event.kind == .alert { return item.displayTitle }
    return item.displayTitle + (item.markedExpected ? " marked as expected" : " recovered")
  }

  var body: some View {
    let rows = entries
    let events = rows.filter(filter.includes)
    let picked =
      events.first { $0.id == selection.selected } ?? events.first { $0.kind == .alert }
      ?? events.first
    VStack(alignment: .leading, spacing: 14) {
      if truncated {
        Label(
          "Some records are missing. Select a shorter historical interval for more detail.",
          systemImage: "exclamationmark.triangle"
        ).foregroundStyle(Color.amber)
      }
      if let incident {
        let token = HistoryEvent.token(incident.id)
        let event = rows.first { $0.id == token }
        detail(incident, event: event, rows: rows)
      } else {
        controls
        FlightChart(events: rows, interval: interval, metric: metric, cursor: $selection.cursor)
          .panel()
        overlaps(rows, at: selection.cursor ?? picked?.peakAt ?? picked?.at ?? interval.upperBound)
        ViewThatFits(in: .horizontal) {
          HStack(alignment: .top, spacing: 14) {
            eventList(events, picked).frame(minWidth: 400)
            eventInfo(picked).frame(minWidth: 315)
          }
          VStack(spacing: 14) {
            eventList(events, picked)
            eventInfo(picked)
          }
        }
      }
    }
    .onChange(of: selection.cursor) { if incident == nil { selection.selectNearest(in: events) } }
    .onChange(of: model.safety.selected) { _, id in
      if let id {
        let token = HistoryEvent.token(id)
        selection.inspect(rows.first { $0.id == token })
      }
    }
    .onChange(of: range) {
      selection.cursor = nil
      selection.selected = nil
      limit = 5
    }
    .onChange(of: model.safety.mark?.at) { if model.safety.mark != nil { range = .mark } }
    .task(
      id:
        "\(range)-\(pastEnd)-\(incident?.id ?? "")-\(model.flight.generation)-\(filter)-\(model.safety.mark?.at.timeIntervalSince1970 ?? 0)"
    ) {
      past = []
      truncated = false
      guard !model.demo, range == .past || incident != nil || range == .mark else { return }
      let bounds = interval
      let version = model.flight.generation
      let includeProcesses = filter == .all || incident != nil
      let now = model.clock
      let page: (rows: [HistoryEvent], truncated: Bool) = await withCheckedContinuation {
        continuation in
        let journal = model.safety.journal
        journal.queue.async {
          let values = try? journal.store?.timeline(
            from: bounds.lowerBound, to: bounds.upperBound,
            at: now, includeProcesses: includeProcesses)
          continuation.resume(returning: values ?? ([], true))
        }
      }
      if !Task.isCancelled, version == model.flight.generation {
        past = page.rows
        truncated = page.truncated
      }
    }
    .sheet(item: $preview) { event in FlightReport(event: event, incident: match(event)) }
  }

  private var controls: some View {
    HStack {
      Menu(range.rawValue) {
        ForEach(FlightRange.allCases, id: \.self) { item in
          Button(item.rawValue) {
            range = item
            pastEnd = model.clock
          }
          .disabled(item == .mark && model.safety.mark == nil)
        }
      }.fixedSize()
      if range == .past {
        DatePicker("Hour ending", selection: $pastEnd, in: ...model.clock).labelsHidden()
      } else if !model.safety.records.isEmpty {
        Menu("Incidents") {
          ForEach(model.safety.records) { item in
            Button(item.family.capitalized + " · " + item.firstSeen.formatted()) {
              model.safety.selected = item.id
              selection.cursor = nil
            }
          }
        }.fixedSize()
      }
      Spacer()
      Button("While you were away") {
        model.flight.awaySince = interval.lowerBound
        model.flight.awayEnd = interval.upperBound
        model.flight.showAway = true
      }.buttonStyle(HWButton())
      Picker("Resource", selection: $metric) {
        Text("Memory").tag(FlightMetric.memory)
        Text("CPU").tag(FlightMetric.cpu)
        Text("Disk").tag(FlightMetric.disk)
      }.pickerStyle(.segmented).labelsHidden().frame(width: 206)
    }
  }

  private func project(_ id: UUID?) -> String {
    model.roots.first {
      $0.id == id?.uuidString || (model.demo && HistoryEvent.token($0.id) == id)
    }.map(model.title) ?? "Mac"
  }

  private func overlaps(_ rows: [HistoryEvent], at time: Date) -> some View {
    let runs = model.sessions.archive.filter {
      $0.start <= time && ($0.end ?? model.clock) >= time && ($0.end != nil || !$0.partial)
    }
    let point = rows.first { $0.isPoint && !$0.contributors.isEmpty && $0.at <= time }
    let gap = rows.contains { $0.isGap && ($0.startedAt ?? $0.at) <= time && $0.at >= time }
    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Overlapping work").font(.headline)
        Spacer()
        Text(time.flightTime).foregroundStyle(Color.muted)
      }
      if gap {
        Text("Collection paused at this time.").foregroundStyle(Color.amber)
      } else {
        ForEach(runs.prefix(4)) { run in
          HStack {
            Button(run.label) {
              model.sessions.selected = run.id
              model.open(.sessions)
            }
            .buttonStyle(.link).lineLimit(1).frame(width: 150, alignment: .leading)
            track(from: run.start, to: run.end ?? model.clock, time: time, color: .current)
          }
        }
        if let point, time.timeIntervalSince(point.at) <= 90 {
          ForEach(point.contributors.prefix(3)) { member in
            HStack {
              Text(project(member.project) + " · " + member.assignment.rawValue).lineLimit(1)
                .frame(width: 150, alignment: .leading)
              track(from: member.since, to: point.at, time: time, color: .violet)
              Text(Measure.bytes(member.bytes)).foregroundStyle(Color.muted)
            }
          }
        } else if runs.isEmpty {
          Text("No overlapping work observed.").foregroundStyle(Color.muted)
        }
      }
    }.panel()
  }

  private func track(from: Date, to: Date, time: Date, color: Color) -> some View {
    let bounds = interval
    let duration = bounds.upperBound.timeIntervalSince(bounds.lowerBound)
    func fraction(_ date: Date) -> CGFloat {
      max(0, min(1, date.timeIntervalSince(bounds.lowerBound) / duration))
    }
    return GeometryReader { frame in
      let width = frame.size.width
      ZStack(alignment: .leading) {
        Rectangle().fill(Color.rule.opacity(0.3))
        RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.3))
          .frame(width: max(2, width * (fraction(to) - fraction(from)))).offset(
            x: width * fraction(from))
        Rectangle().fill(Color.muted).frame(width: 1).offset(x: width * fraction(time))
      }
    }.frame(height: 18).accessibilityLabel("Observed from \(from.flightTime) to \(to.flightTime)")
  }

  private func eventList(_ events: [HistoryEvent], _ picked: HistoryEvent?) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Event history").font(.headline)
        Spacer()
        Menu(filter.rawValue) {
          ForEach(FlightFilter.allCases, id: \.self) { option in
            Button(option.rawValue) {
              filter = option
              limit = 5
            }
          }
        }.fixedSize()
      }
      if events.isEmpty { Text("No events in this interval.").foregroundStyle(Color.muted) }
      ForEach(events.prefix(limit)) { event in
        Button {
          selection.cursor = event.at
          selection.selected = event.id
        } label: {
          HStack {
            Text(event.at.flightTime).foregroundStyle(Color.muted).frame(
              width: 68, alignment: .leading)
            Circle().fill(event.tint).frame(width: 7, height: 7)
            Text(caption(event)).lineLimit(1)
            Spacer(minLength: 4)
            Text(project(event.project)).foregroundStyle(Color.muted).lineLimit(1)
          }.padding(.horizontal, 7).frame(height: 28).contentShape(Rectangle())
            .background(
              event.id == picked?.id ? Color.selectedRow : Color.clear,
              in: RoundedRectangle(cornerRadius: 5))
        }.buttonStyle(.plain)
      }
      if events.count > limit { Button("Show more") { limit += 25 }.buttonStyle(.link) }
    }.frame(maxWidth: .infinity, alignment: .leading).panel()
  }

  @ViewBuilder private func eventInfo(_ event: HistoryEvent?) -> some View {
    if let event {
      VStack(alignment: .leading, spacing: 12) {
        Text(caption(event)).font(.headline)
        Text(event.at.formatted()).foregroundStyle(Color.muted)
        if let date = event.recoveredAt {
          Label((event.markedExpected == true ? "Marked as expected at " : "Recovered at ") + date.flightTime, systemImage: "checkmark.circle").foregroundStyle(
            Color.hwGreen)
        }
        if let item = match(event), item.family == DetectionRule.duplicate.rawValue {
          Text(item.serviceSummary)
        } else if let bytes = event.memoryBytes {
          Text((event.peakAt == nil ? "Memory " : "Peak memory ") + Measure.bytes(bytes))
        }
        if let delta = event.changeBytes { Text("Change " + Measure.bytes(delta, signed: true)) }
        if let start = event.startedAt, let duration = event.duration {
          Text("Duration " + Measure.age(start, now: start.addingTimeInterval(duration)))
        }
        if event.coverage != .live { Text("Partial coverage").foregroundStyle(Color.amber) }
        HStack {
          if let item = match(event) {
            Button("Inspect incident") {
              selection.cursor = event.peakAt
              model.safety.selected = item.id
            }
            .buttonStyle(HWButton(primary: true))
          }
          Button("Copy report") { preview = event }.buttonStyle(HWButton())
        }
      }.frame(maxWidth: .infinity, alignment: .leading).panel()
    }
  }

  @ViewBuilder private func detail(_ item: Incident, event: HistoryEvent?, rows: [HistoryEvent])
    -> some View
  {
    let end = item.resolvedAt ?? item.lastSeen
    HStack {
      Text(item.displayTitle).font(.title2.bold())
      Text(item.isActive ? (item.stale ? "No recent reading" : "Active") : item.markedExpected ? "Expected" : "Recovered")
        .foregroundStyle(item.isActive ? Color.amber : Color.hwGreen)
      Spacer()
      if let event { Button("Copy report") { preview = event }.buttonStyle(HWButton()) }
      Button("Open timeline") {
        model.safety.selected = nil
        selection.selected = event?.id
        if item.firstSeen < model.clock.addingTimeInterval(-3600) {
          pastEnd = min(model.clock, item.firstSeen.addingTimeInterval(1800))
          range = .past
        }
      }.buttonStyle(HWButton())
    }
    if item.family == DetectionRule.duplicate.rawValue {
      DuplicateServiceReview(model: model, item: item)
      HStack {
        stat("Started", item.firstSeen.flightTime, item.firstSeen.formatted(date: .abbreviated, time: .omitted))
        Divider()
        stat("Duration", Measure.age(item.firstSeen, now: end),
          (item.isActive ? "Last seen " : item.markedExpected ? "Reviewed " : "Recovered ") + end.flightTime)
        Divider()
        stat("Peak processes", item.peak.map(String.init) ?? "—", "Largest matching group")
      }.fixedSize(horizontal: false, vertical: true).panel()
    } else {
      resourceDetail(item, event: event, rows: rows)
    }
  }

  @ViewBuilder private func resourceDetail(_ item: Incident, event: HistoryEvent?, rows: [HistoryEvent]) -> some View {
    let peak = event?.peakAt
    let end = item.resolvedAt ?? item.lastSeen
    if item.isActive { AlertCard(model: model, item: item) }
    IncidentNextStep(model: model, item: item)
    HStack {
      stat(
        "Started", item.firstSeen.flightTime,
        item.firstSeen.formatted(date: .abbreviated, time: .omitted))
      Divider()
      stat(
        "Duration", Measure.age(item.firstSeen, now: end),
        (item.isActive ? "Last seen " : "Recovered ") + end.flightTime)
      if item.usesMemoryChart {
        Divider()
        stat("Peak used", Measure.bytes(event?.memoryBytes), peak?.flightTime ?? "No reading")
        Divider()
        stat("Swap at peak", Measure.bytes(event?.swapBytes), "System total")
      }
    }.fixedSize(horizontal: false, vertical: true).panel()
    if item.usesMemoryChart {
      FlightChart(events: rows, interval: interval, metric: .memory, cursor: $selection.cursor).panel()
      contributors(item, event: event, rows: rows)
    } else if item.family.contains("CPU") || item.family == DetectionRule.thermal.rawValue {
      FlightChart(events: rows, interval: interval, metric: .cpu, cursor: $selection.cursor).panel()
    } else if ["volume", "growth", "disk budget", "Run disk budget", "Rapid allocation", "Rapid file creation"].contains(item.family) {
      FlightChart(events: rows, interval: interval, metric: .disk, cursor: $selection.cursor).panel()
    }
    if let observation = model.workers.agents.evidence[item.id] {
      AgentObservation(model: model, observation: observation)
    }
    if item.family == "volume" {
      Forecast(model: model, item: item)
      if item.isActive && !item.stale { FolderChanges(model: model) }
    } else if let root = model.roots.first(where: { $0.id == item.projectID }) {
      InvestigationPanel(model: model, root: root, item: item)
    }
  }

  @ViewBuilder private func contributors(_ item: Incident, event: HistoryEvent?, rows: [HistoryEvent]) -> some View {
    let focus =
      selection.cursor.flatMap { date in
        rows.filter { $0.isPoint && !$0.contributors.isEmpty }.min {
          abs($0.at.timeIntervalSince(date)) < abs($1.at.timeIntervalSince(date))
        }
      } ?? event
    let inGap = rows.contains { row in
      guard let cursor = selection.cursor, row.isGap else { return false }
      return (row.startedAt ?? row.at.addingTimeInterval(-5)) <= cursor && cursor <= row.at
    }
    let members: [Contributor] = inGap ? [] : (focus?.contributors ?? [])
    HStack(alignment: .top, spacing: 14) {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text("Largest increases").font(.headline)
          Spacer()
          Text("Change").foregroundStyle(Color.muted)
          Text(selection.cursor == nil ? "At peak" : "Observed").foregroundStyle(Color.muted)
        }
        if members.isEmpty { Text("No saved contributors.").foregroundStyle(Color.muted) }
        ForEach(members) { entry in
          Divider()
          HStack {
            VStack(alignment: .leading, spacing: 4) {
              Text(project(entry.project) + " · " + String(entry.id.uuidString.prefix(4)))
                .lineLimit(1)
              Text(entry.assignment.rawValue.capitalized + " · " + entry.since.flightTime)
                .font(.caption).foregroundStyle(Color.muted)
            }
            Spacer()
            Text(Measure.bytes(entry.change, signed: true)).foregroundStyle(Color.amber)
            Text(Measure.bytes(entry.bytes)).frame(width: 72, alignment: .trailing)
          }
        }
      }.frame(maxWidth: .infinity, alignment: .leading).panel()
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Text("Evidence").font(.headline)
          Spacer()
          Text("Partial").foregroundStyle(Color.amber)
        }
        if let first = members.first {
          Text("The largest recorded contributor used \(Measure.bytes(first.bytes)).")
          if let exit = rows.first(where: { $0.kind == .exitObserved && $0.subject == first.id }) {
            Text("Exit observed at \(exit.at.flightTime).")
          }
        }
        if rows.contains(where: \.isGap) {
          Label("Collection gap", systemImage: "pause.circle").foregroundStyle(Color.amber)
        }
        Text("Short processes can fall between samples. Overlap does not establish a cause.")
          .foregroundStyle(Color.muted)
        if let run = model.sessions.archive.first(where: {
          $0.start <= item.firstSeen && ($0.end ?? model.clock) >= item.firstSeen
            && $0.project == item.projectID
        }) {
          Button("Inspect session") {
            model.sessions.selected = run.id
            model.open(.sessions)
          }
          .buttonStyle(HWButton())
        }
      }.frame(maxWidth: .infinity, alignment: .leading).panel()
    }
  }

  private func stat(_ title: String, _ value: String, _ note: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).foregroundStyle(Color.muted)
      Text(value).font(.title2.weight(.semibold))
      Text(note).font(.caption).foregroundStyle(Color.muted)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct FlightReport: View {
  let event: HistoryEvent
  let incident: Incident?
  @Environment(\.dismiss) private var dismiss
  private var details: [String: Any] {
    var report = event.redacted
    if let item = incident {
      report["incident"] = item.displayTitle
      if item.family == DetectionRule.duplicate.rawValue {
        report["largestGroupCount"] = item.measured
        if case .listeners(let ports, let truncated) = item.evidence {
          report["observedListeningPorts"] = ports
          report["portsTruncated"] = truncated
        }
      } else {
        report["reading"] = item.reading
        report["suggestion"] = item.guidance
      }
    }
    return report
  }
  var body: some View {
    let data = try? JSONSerialization.data(
      withJSONObject: details, options: [.prettyPrinted, .sortedKeys])
    let report = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    VStack(alignment: .leading, spacing: 14) {
      Text("Review private report").font(.title2.bold())
      Text("The report contains anonymous IDs, times and measurements.").foregroundStyle(
        Color.muted)
      ScrollView { Text(report).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Copy report") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(report, forType: .string)
          dismiss()
        }.disabled(report.isEmpty).keyboardShortcut(.defaultAction)
      }
    }.padding(22).frame(width: 510, height: 430)
  }
}

struct FlightAwayBanner: View {
  let model: Monitor
  var body: some View {
    if model.flight.hasReturnSummary, model.page == .overview, model.focused == nil {
      HStack {
        Label("While you were away", systemImage: "clock.arrow.circlepath").font(.headline)
        Spacer()
        Button("Dismiss") { model.flight.hasReturnSummary = false }.buttonStyle(.link)
        Button("Review") {
          model.flight.hasReturnSummary = false
          model.flight.showAway = true
        }.buttonStyle(HWButton())
      }.panel(12)
    }
  }
}

struct FlightAway: View {
  let model: Monitor
  @Environment(\.dismiss) private var dismiss
  @State private var cursor: Date?

  var body: some View {
    let end = model.flight.awayEnd ?? model.clock
    let start = min(
      model.flight.awaySince ?? end.addingTimeInterval(-3600), end.addingTimeInterval(-1))
    let rows = model.flight.history.filter { (start...end).contains($0.at) }
    let resolved = model.safety.records.filter {
      ($0.resolvedAt ?? .distantPast) >= start && ($0.resolvedAt ?? .distantFuture) <= end
    }
    let runs = model.sessions.archive.filter {
      ($0.end ?? .distantPast) >= start && ($0.end ?? .distantFuture) <= end
    }
    let remaining = model.sessions.rows.filter { !$0.survivors.isEmpty }
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Label("While you were away", systemImage: "clock.arrow.circlepath").font(.title2.bold())
        Spacer()
        Text(model.safety.active.isEmpty ? "No active alerts" : "Needs attention")
          .foregroundStyle(model.safety.active.isEmpty ? Color.hwGreen : Color.amber)
      }
      Text(start.formatted() + " – " + end.flightTime).foregroundStyle(Color.muted)
      Text(coverage(rows, start: start, end: end)).font(.callout).foregroundStyle(Color.muted)
      FlightChart(
        events: rows, interval: start...end, metric: .memory, cursor: $cursor, compact: true
      ).panel()
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(model.safety.active) { item in
            row(item.family.capitalized, "Open since " + item.firstSeen.flightTime, "Review") {
              dismiss()
              model.showIncident(item.id)
            }
          }
          ForEach(resolved) { item in
            row(
              item.family == "pressure"
                ? "Memory pressure returned to normal" : item.displayTitle + (item.markedExpected ? " marked as expected" : " recovered"),
              (item.resolvedAt ?? item.lastSeen).flightTime + " · "
                + Measure.age(item.firstSeen, now: item.resolvedAt ?? item.lastSeen), "Incident"
            ) {
              dismiss()
              model.showIncident(item.id)
            }
          }
          if let run = runs.first {
            row(
              runs.count == 1 ? "1 tracked run finished" : "\(runs.count) tracked runs finished",
              "Last finish " + (runs.compactMap(\.end).max() ?? end).flightTime, "Sessions"
            ) {
              dismiss()
              model.sessions.selected = run.id
              model.open(.sessions)
            }
          }
          ForEach(remaining) { run in
            row(
              "\(run.survivors.count) workers still running",
              Measure.bytes(run.survivorBytes) + " in use now", "Review"
            ) {
              dismiss()
              model.sessions.selected = run.id
              model.open(.sessions)
            }
          }
          if remaining.isEmpty, let last = rows.first(where: { $0.kind == .remainingWorkers }),
             let count = last.workers, count > 0 {
            row("\(count) workers observed after a run", "Last seen " + last.at.flightTime, "Timeline") {
              dismiss()
              model.safety.selected = nil
              model.open(.incidents)
            }
          } else if remaining.isEmpty && runs.isEmpty && resolved.isEmpty && model.safety.active.isEmpty {
            Text("No incidents or completed runs observed.").foregroundStyle(Color.muted)
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }.frame(maxHeight: 188)
      HStack {
        Spacer()
        Button("Dismiss") { dismiss() }.buttonStyle(HWButton()).keyboardShortcut(.cancelAction)
        Button("Open timeline") {
          dismiss()
          model.safety.selected = nil
          model.open(.incidents)
        }.buttonStyle(HWButton(primary: true)).keyboardShortcut(.defaultAction)
      }
    }.padding(22).frame(width: 570).background(Color.hwBackground)
  }

  private func coverage(_ rows: [HistoryEvent], start: Date, end: Date) -> String {
    let asleep = rows.filter { $0.kind == .sleep }.reduce(0.0) {
      $0 + max(0, $1.at.timeIntervalSince(max($1.startedAt ?? $1.at, start)))
    }
    var monitored = 0.0
    var last: Date?
    for row in rows.reversed() {
      if row.isGap { last = nil }
      guard row.isPoint else { continue }
      if let last, row.at.timeIntervalSince(last) <= 95 {
        monitored += row.at.timeIntervalSince(last)
      }
      last = row.at
    }
    let unknown = max(0, end.timeIntervalSince(start) - monitored - asleep)
    func span(_ seconds: Double) -> String {
      Measure.age(start, now: start.addingTimeInterval(seconds))
    }
    return "\(span(monitored)) monitored · \(span(asleep)) asleep · \(span(unknown)) unobserved"
  }

  private func row(
    _ title: String, _ detail: String, _ button: String, action: @escaping () -> Void
  ) -> some View {
    VStack {
      Divider()
      HStack {
        VStack(alignment: .leading, spacing: 4) {
          Text(title).fontWeight(.semibold)
          Text(detail).font(.callout).foregroundStyle(Color.muted)
        }
        Spacer()
        Button(button, action: action).buttonStyle(HWButton())
      }
    }
  }
}
