import AppKit
import Charts
import HighwaterCore
import SwiftUI

struct RunDetailsPanel: View {
  let model: Monitor
  let record: SessionRecord
  @State private var compare = false
  @State private var task = ""
  @State private var workload = ""
  @State private var outcome = RunOutcome.unknown

  private var changed: Bool {
    task != (record.task ?? "") || workload != (record.workload ?? "")
      || outcome != (record.outcome ?? .unknown)
  }

  private func save() {
    guard let i = model.sessions.archive.firstIndex(where: { $0.id == record.id }) else { return }
    func clean(_ input: String) -> String? {
      let text = String(input.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
      return text.isEmpty ? nil : text
    }
    model.sessions.archive[i].task = clean(task)
    model.sessions.archive[i].workload = clean(workload)
    model.sessions.archive[i].outcome = outcome
    model.sessions.save()
    task = model.sessions.archive[i].task ?? ""
    workload = model.sessions.archive[i].workload ?? ""
    model.detection.refreshComparisons(model)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Label("Tracked run · " + String(record.id.prefix(6)), systemImage: "terminal").font(
          .headline)
        Spacer()
        if record.end == nil {
          Button("Add checkpoint") {
            model.sessions.checkpoint(runID: record.id, at: Date())
          }.disabled(!model.sessions.rows.contains { $0.id == record.id && $0.state == .running })
        }
        Button("Compare runs") { compare = true }.disabled(record.end == nil || changed)
      }
      if let root = model.roots.first(where: { $0.id == record.project }) {
        Text("Checkout · " + root.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
      }
      HStack {
        Text("Elapsed · " + Measure.age(record.start, now: record.end ?? model.clock))
        Spacer()
        Text("CPU time · " + (record.cpuSeconds.map { String(format: "%.1f s", $0) } ?? "—"))
        Spacer()
        Text("Writes · " + Measure.bytes(record.writtenBytes))
      }.monospacedDigit()
      Text(
        "\(record.intervals ?? 0) observed intervals. CPU time and writes are estimates between samples. Short processes can be missed."
      )
      .foregroundStyle(Color.muted).font(.callout)
      HStack {
        TextField("Task label", text: $task).accessibilityLabel("Task label")
        TextField("Workload settings", text: $workload).accessibilityLabel("Workload settings")
        if record.end != nil {
          Picker("Outcome", selection: $outcome) {
            ForEach(RunOutcome.allCases, id: \.self) { item in
              Text(item.rawValue.capitalized).tag(item)
            }
          }.fixedSize()
        }
        Button("Save", action: save).disabled(!changed)
      }.disabled(model.demo)
      Text(
        "Optional local labels · Use the same task and workload for repeat runs. Confirm the outcome to include a run."
      )
      .font(.callout).foregroundStyle(Color.muted)
      if let points = record.checkpoints, !points.isEmpty {
        DisclosureGroup("Checkpoints · \(points.count)") {
          ForEach(points.indices, id: \.self) { i in
            let point = points[i]
            HStack {
              Text(point.date.formatted(date: .omitted, time: .standard))
              Spacer()
              Text("Memory " + Measure.bytes(point.memory))
              Text("Growth " + Measure.bytes(point.growth, signed: true))
              Text("Writes " + Measure.bytes(point.writes))
              Text("CPU " + (point.cpu.map { String(format: "%.1f s", $0) } ?? "—"))
            }.font(.callout).monospacedDigit()
          }
        }
      }
    }.panel().onAppear {
      task = record.task ?? ""
      workload = record.workload ?? ""
      outcome = record.outcome ?? .unknown
    }.sheet(isPresented: $compare) {
      CompareRuns(model: model, id: record.id)
    }
  }
}

extension RunMetric {
  fileprivate var title: String {
    switch self {
    case .peakBytes: "Peak memory"
    case .durationSeconds: "Duration"
    case .cpuSeconds: "CPU time"
    case .writtenBytes: "Writes"
    case .growthBytes: "Disk growth"
    }
  }

  fileprivate func format(_ value: Double?, signed: Bool = false) -> String {
    guard let value else { return "—" }
    if self == .durationSeconds || self == .cpuSeconds {
      return (signed && value > 0 ? "+" : "") + String(format: "%.1f s", value)
    }
    return Measure.bytes(Int64(exactly: value.rounded()), signed: signed)
  }
}

extension RunDifference {
  fileprivate var formattedChange: String {
    metric.format(change, signed: true) + (percent.map { String(format: " (%+.1f%%)", $0) } ?? "")
  }
}

struct CompareRuns: View {
  let model: Monitor
  let id: String
  @Environment(\.dismiss) private var dismiss
  @State private var selected: String?
  @State private var metric = RunMetric.peakBytes

  private var archive: [SessionRecord] { model.sessions.archive }
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Text("Compare runs").font(.title2.bold())
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
      }
      if let record = archive.first(where: { $0.id == id }) {
        let result = RunComparison(
          record.measurement, history: archive.map(\.measurement), selected: selected)
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            HStack {
              Text("Run " + String(id.prefix(6)) + " · " + (record.task ?? "No task label"))
                .lineLimit(1)
              Spacer()
              Button("Copy comparison") { copy(result) }.disabled(!result.sufficient)
            }
            baselinePicker(for: record)
            if let reason = result.run.exclusion {
              Label(reason, systemImage: "info.circle")
            } else if !result.sufficient {
              Label(
                "Insufficient history · \(result.references.count) of \(result.required) matches",
                systemImage: "info.circle")
            } else {
              RunProgressChart(archive: archive, result: result, metric: $metric)
            }
            results(result)
            if result.contention {
              Label(
                "Other runs overlapped. Disk growth is shared. The writer is unknown.",
                systemImage: "clock")
            }
            if !result.exclusions.isEmpty {
              DisclosureGroup("Excluded runs · \(result.exclusions.count)") {
                ForEach(archive.filter { result.exclusions[$0.id] != nil }) { entry in
                  HStack {
                    Text(String(entry.id.prefix(6)) + " · " + entry.start.formatted())
                    Spacer()
                    Text(result.exclusions[entry.id] ?? "")
                  }.font(.callout)
                }
              }
            }
            Button("See timeline") {
              dismiss()
              model.open(.incidents)
            }
          }.padding(2)
        }
      } else {
        Text("This run is no longer available.")
      }
    }.padding(22).frame(width: 700, height: 610)
  }

  private func baselinePicker(for record: SessionRecord) -> some View {
    let previous = archive.filter {
      $0.id != id && $0.project == record.project && $0.start < record.start
    }
    return Picker("Baseline", selection: $selected) {
      Text("Median of 5 previous runs").tag(String?.none)
      ForEach(previous) { prior in
        let task = prior.task ?? "No label"
        let title = "\(prior.id.prefix(6)) · \(prior.start.formatted()) · \(task)"
        Text(title).tag(Optional(prior.id))
      }
    }
  }

  private func results(_ result: RunComparison) -> some View {
    VStack(alignment: .leading, spacing: 11) {
      Text("Build results · \(result.references.count) matching runs").font(.headline)
      Grid(alignment: .trailing, horizontalSpacing: 20, verticalSpacing: 9) {
        GridRow {
          Text("Measurement").gridColumnAlignment(.leading)
          Text("This run")
          Text(selected == nil ? "Median" : "Baseline")
          Text("Change")
          Text("Spread")
        }.foregroundStyle(Color.muted)
        ForEach(RunMetric.allCases, id: \.self) { key in
          let item = result.differences.first { $0.metric == key }
          Divider()
          GridRow {
            Text(key.title)
            Text(key.format(result.run.values[key]))
            Text(key.format(item?.baseline))
            Text(item?.formattedChange ?? "—")
            Text(selected == nil ? key.format(item?.spread) : "—")
          }
        }
      }.monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
      Text("Spread is the median absolute deviation. A zero baseline has no percentage change.")
        .font(.callout).foregroundStyle(Color.muted)
    }.panel()
  }

  private func copy(_ result: RunComparison) {
    let lines = result.differences.map { item in
      item.metric.title + " · " + item.metric.format(item.value) + " vs. "
        + item.metric.format(item.baseline) + " · " + item.formattedChange
    }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(
      ([
        "Baseline count · \(result.references.count)",
        result.contention ? "Other sessions overlapped." : "No overlap observed.",
      ] + lines).joined(separator: "\n"), forType: .string)
  }
}

struct RunProgress: Codable, Sendable, Equatable {
  let elapsed: Double
  let memory: Int64?
  let cpu: Double?
  let writes: Int64?
}

private struct RunProgressChart: View {
  let archive: [SessionRecord]
  let result: RunComparison
  @Binding var metric: RunMetric

  private func bins(_ run: MeasuredRun) -> [Int: Double] {
    guard let duration = run.values[.durationSeconds], duration > 0,
      let samples = archive.first(where: { $0.id == run.id })?.progress
    else { return [:] }
    var bins = [Int: Double]()
    for point in samples {
      guard let index = Int(exactly: (point.elapsed / duration * 10).rounded()) else { continue }
      guard (0...10).contains(index) else { continue }
      switch metric {
      case .peakBytes: bins[index] = point.memory.map(Double.init)
      case .cpuSeconds: bins[index] = point.cpu
      default: bins[index] = point.writes.map(Double.init)
      }
    }
    return bins
  }

  var body: some View {
    let current = bins(result.run)
    let prior = result.references.map(bins)
    VStack(alignment: .leading) {
      HStack {
        Text("By run progress").font(.headline)
        Spacer()
        Picker("Measurement", selection: $metric) {
          Text("Memory").tag(RunMetric.peakBytes)
          Text("CPU time").tag(RunMetric.cpuSeconds)
          Text("Writes").tag(RunMetric.writtenBytes)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 290)
      }
      if current.isEmpty || prior.contains(where: { $0.isEmpty }) {
        Text("Progress samples are unavailable.").foregroundStyle(Color.muted)
      } else {
        Chart {
          ForEach(0...10, id: \.self) { index in
            let values = prior.compactMap { $0[index] }.sorted()
            if let value = current[index] {
              PointMark(x: .value("Progress", index * 10), y: .value(metric.title, value))
                .foregroundStyle(by: .value("Series", "This run"))
            }
            if values.count == prior.count {
              PointMark(
                x: .value("Progress", index * 10), y: .value(metric.title, values[values.count / 2])
              )
              .foregroundStyle(by: .value("Series", prior.count == 1 ? "Baseline" : "Median of 5"))
            }
          }
        }.chartXAxisLabel("Run progress (%)").chartYAxis {
          AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { mark in
            AxisGridLine()
            AxisValueLabel { Text(metric.format(mark.as(Double.self))) }
          }
        }.frame(height: 145)
        Text("Last sample near each 10% step. Gaps indicate missing observations.").font(.caption)
      }
    }.panel()
  }
}
