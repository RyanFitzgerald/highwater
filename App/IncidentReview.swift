import AppKit
import HighwaterCore
import ProcessKit
import SafetyKit
import SwiftUI

func servicePorts(_ ports: [UInt16]) -> String {
  ports.map { ":\($0)" }.joined(separator: "  ")
}

struct ListenerSignature: Hashable {
  let id: ProcessInstanceID
  let image: String?
  let parent: Int32
  let ports: [UInt16]

  static func members(_ groups: [DuplicateServer], in snapshot: ProcessSnapshot) -> Set<Self> {
    let ids = Set(groups.flatMap(\.instances))
    return Set(
      snapshot.processes.filter { ids.contains($0.id) }.map {
        Self(
          id: $0.id, image: $0.executableID, parent: $0.parentPID, ports: $0.listeningPorts.sorted()
        )
      })
  }
}

struct ServiceReview {
  let groups: [[ProcessSample]]
  let signature: Set<ListenerSignature>
  let observedAt: Date

  static func sharedParent(_ samples: [ProcessSample]) -> Int32? {
    guard samples.count > 1, let pid = samples.first?.parentPID, pid > 1,
      samples.allSatisfy({ $0.parentPID == pid })
    else { return nil }
    return pid
  }

  @MainActor init?(_ item: Incident, model: Monitor, now: Date = Date()) {
    guard item.family == DetectionRule.duplicate.rawValue, item.isActive, !item.stale,
      model.safety.active.contains(where: { $0.id == item.id && !$0.stale }),
      let id = item.projectID, model.roots.contains(where: { $0.id == id && !$0.shared }),
      let snapshot = model.workers.snapshot, snapshot.censusComplete,
      (0...20).contains(now.timeIntervalSince(snapshot.observedAt)),
      snapshot.observedAt >= item.firstSeen,
      snapshot.projects.contains(where: { $0.id == id && $0.resourceCoverage == .live })
    else { return nil }
    let matches = snapshot.duplicateServers.filter { $0.projectID == id }
    guard !matches.isEmpty else { return nil }
    let samples = Dictionary(uniqueKeysWithValues: snapshot.processes.map { ($0.id, $0) })
    let rows = matches.map { match in
      match.instances.compactMap { samples[$0] }.sorted {
        $0.id.startSeconds == $1.id.startSeconds
          ? $0.id.startMicroseconds < $1.id.startMicroseconds
          : $0.id.startSeconds < $1.id.startSeconds
      }
    }
    guard zip(matches, rows).allSatisfy({ $0.instances.count == $1.count }) else { return nil }
    groups = rows
    signature = ListenerSignature.members(matches, in: snapshot)
    observedAt = snapshot.observedAt
  }
}

extension Incident {
  var markedExpected: Bool {
    family == DetectionRule.duplicate.rawValue && acknowledged && state == .resolved
  }

  var displayTitle: String {
    if family == DetectionRule.duplicate.rawValue { return "Possible duplicate service" }
    if family == "pressure" { return "Memory pressure" }
    if family == "volume" { return "Low disk space" }
    if family == "growth" { return "Rapid disk growth" }
    return family.prefix(1).uppercased() + family.dropFirst()
  }

  var serviceSummary: String {
    let count = measured.map { "\($0) processes" } ?? "Multiple processes"
    if case .listeners(let ports, let truncated) = evidence {
      return count + " in the largest group · Ports " + servicePorts(ports)
        + (truncated ? " …" : "")
    }
    return count + " with the same executable listened on different ports."
  }
}

struct DuplicateServiceReview: View {
  let model: Monitor
  let item: Incident
  @State private var stop: ManualStopTarget?
  @State private var copied: ProcessInstanceID?
  private var project: String {
    model.roots.first { $0.id == item.projectID }.map(model.title) ?? "Project unavailable"
  }

  var body: some View {
    let review = ServiceReview(item, model: model, now: max(model.clock, Date()))
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Label(project, systemImage: "folder").font(.headline).lineLimit(1).truncationMode(.middle)
        Spacer()
        if item.isActive {
          Button {
            Task {
              await model.workers.sample(model, force: true)
              if model.active { model.detection.tick(model) }
            }
          } label: {
            Label("Check again", systemImage: "arrow.clockwise")
          }
          .disabled(model.workers.sampling || model.demo || !model.active)
          .keyboardShortcut("r")
          AlertCard(model: model, item: item).snooze
        }
      }
      if let review {
        Text("Highwater found multiple copies of the same executable listening on different ports.")
          .fixedSize(horizontal: false, vertical: true)
        ForEach(review.groups.indices, id: \.self) { index in
          group(review.groups[index])
        }
        HStack {
          Text(
            "Stop affects every port on the selected process. If Stop is unavailable, check the PID in Activity Monitor or use the original terminal."
          )
          .font(.callout).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
          Spacer()
          Button("Activity Monitor ↗") {
            NSWorkspace.shared.open(
              URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
          }.disabled(model.demo)
        }
        Divider()
        HStack {
          VStack(alignment: .leading, spacing: 4) {
            Text("Need all of these services?").fontWeight(.medium)
            Text(
              "Clear this warning until the processes, parents or ports change, or Highwater quits. All services keep running."
            )
            .foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
          }
          Spacer()
          Button("Mark as expected") {
            model.detection.markExpected(item, review: review, in: model)
          }
          .buttonStyle(HWButton(primary: true)).disabled(model.demo || model.benchmark)
        }
        Text("Checked " + review.observedAt.formatted(date: .omitted, time: .standard))
          .font(.callout).foregroundStyle(Color.muted)
      } else {
        Text(item.serviceSummary).textSelection(.enabled)
        if item.markedExpected {
          Label("Marked as expected. No process was stopped.", systemImage: "checkmark.circle")
            .foregroundStyle(Color.hwGreen)
          if model.detection.isExpected(item) {
            Button("Undo") {
              Task {
                await model.workers.sample(model, force: true)
                if model.active { model.detection.undoExpected(item, in: model) }
              }
            }.disabled(model.workers.sampling)
          }
        } else if item.isActive {
          Text(
            "Waiting for a complete reading. The services may have changed since the last check."
          )
          .foregroundStyle(Color.muted)
          Button("Show listening ports") {
            model.listeningOnly = true
            model.open(.processes)
          }
        } else {
          Text("The match cleared. The original processes may have exited or changed ports.")
            .foregroundStyle(Color.muted)
        }
      }
    }.buttonStyle(HWButton()).panel()
      .sheet(item: $stop) { ManualStopSheet(model: model, target: $0) }
  }

  private func group(_ processes: [ProcessSample]) -> some View {
    let shared = ServiceReview.sharedParent(processes)
    return VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text(processes.first?.name ?? "Service").fontWeight(.semibold)
        Text("· \(processes.count) processes").foregroundStyle(Color.muted)
        Spacer()
        Text("Oldest first").foregroundStyle(Color.muted)
      }.padding(12).background(Color.tableHeading)
      if let shared, let oldest = processes.first {
        let parent = parent(of: oldest)
        HStack {
          VStack(alignment: .leading, spacing: 5) {
            Label(
              "Shared parent · " + (parent.map { $0.name + " · " } ?? "") + "PID " + String(shared),
              systemImage: "arrow.triangle.branch"
            ).fontWeight(.medium)
            Text(
              "These may be workers of one service. If you started one server, keep them together."
            )
            .font(.callout).foregroundStyle(Color.muted).fixedSize(
              horizontal: false, vertical: true)
          }
          Spacer()
          if let parent {
            Button("Inspect parent") {
              model.workers.inspected = ProcessTarget(id: parent.id, name: parent.name)
            }
          }
        }.padding(12)
      } else {
        Text(
          "Compare the parent processes and launch times. If you started a server twice, check which port your app uses before stopping the other copy."
        )
        .font(.callout).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
      }
      ForEach(processes) { sample in
        Divider()
        service(sample, shared: shared != nil)
      }
    }.clipShape(RoundedRectangle(cornerRadius: 9))
      .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.rule))
  }

  private func parent(of sample: ProcessSample) -> ProcessSample? {
    model.workers.live.first {
      $0.id.pid == sample.parentPID
        && ($0.id.startSeconds, $0.id.startMicroseconds) <= (
          sample.id.startSeconds, sample.id.startMicroseconds
        )
    }
  }

  private func service(_ sample: ProcessSample, shared: Bool) -> some View {
    let parentLabel =
      shared
      ? ""
      : "Parent " + (parent(of: sample)?.name ?? "unknown")
        + " · PID " + String(sample.parentPID) + "   ·   "
    let started = Date(timeIntervalSince1970: Double(sample.id.startSeconds))
    return VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .firstTextBaseline) {
        Text(servicePorts(sample.listeningPorts)).font(
          .system(.body, design: .monospaced).weight(.semibold)
        )
        .foregroundStyle(Color.activeText).textSelection(.enabled)
        Text("PID " + String(sample.id.pid)).textSelection(.enabled)
        Spacer()
        Text(Measure.bytes(sample.footprintBytes))
        Text(percent(sample.cpuPercent) + " CPU").foregroundStyle(Color.muted)
      }
      Text(parentLabel + "Started " + started.formatted(date: .abbreviated, time: .standard))
        .font(.callout).foregroundStyle(Color.muted).textSelection(.enabled)
      HStack {
        Text(sample.explanation).font(.callout).foregroundStyle(Color.muted)
        Spacer()
        Button("Inspect") {
          model.workers.inspected = ProcessTarget(
            id: sample.id, name: sample.name, requiredPorts: sample.listeningPorts)
        }
        Button(copied == sample.id ? "Copied" : "Copy PID") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(String(sample.id.pid), forType: .string)
          copied = sample.id
        }
        if let selection = ManualStopTarget(sample, ports: sample.listeningPorts, model: model) {
          Button {
            stop = selection
          } label: {
            Text("Stop…").foregroundStyle(Color.danger)
          }
        }
      }
    }.padding(12)
  }
}

extension Incident {
  var usesMemoryChart: Bool { family == "pressure" || family.lowercased().contains("memory") }

  var reading: String? {
    guard let value = measured, family != "pressure" else { return nil }
    let rule = DetectionRule(rawValue: family)
    func format(_ value: Int64) -> String {
      switch rule {
      case .restart: return "\(value) starts"
      case .cpu, .idle: return "\(value)% CPU"
      case .regression: return "\(value)% slower"
      case .thermal: return "\(value) s"
      case .files: return "\(value) files"
      case .survivor: return "\(value) remaining"
      default: return family == "Worker burst" ? "\(value) new workers" : Measure.bytes(value)
      }
    }
    guard let threshold, rule != .survivor, rule != .memory else { return format(value) }
    return "\(format(value)) · Threshold \(format(threshold))"
  }

  var guidance: String {
    switch family {
    case "volume":
      return "Check which folders grew. Review generated files before moving anything to the Trash."
    case "growth", "disk budget", "Run disk budget":
      return "Check the largest folder changes. Pause the writing task if growth is unexpected."
    case "Memory budget", "Run memory budget":
      return "Check which workers use the most memory. Reduce concurrency if several tasks overlap."
    case "Worker burst":
      return "Check the parent process for repeated launches before stopping individual workers."
    case "pressure":
      return
        "Review the largest increases below. Pause optional work or reduce concurrent builds if pressure persists."
    case "High CPU", "High CPU during absence":
      return
        "Check which processes are still busy. CPU use of 100% represents one core. Pause unnecessary builds or watchers."
    case "Restart loop":
      return
        "Check the service logs for startup errors. Pause the supervisor if it keeps restarting the same service."
    case "Unusual upload":
      return
        "Check which apps sent data. Pause unexpected sync or upload tasks. Estimates can include local traffic."
    case "Sustained thermal pressure":
      return
        "Check sustained CPU use and power conditions. Reduce parallel work until the Mac cools."
    default:
      return DetectionRule(rawValue: family)?.advice
        ?? "Review the recorded changes before taking action."
    }
  }
}

struct IncidentNextStep: View {
  let model: Monitor
  let item: Incident
  @State private var compare = false
  private var root: Root? { model.roots.first { $0.id == item.projectID } }
  private var isCPU: Bool { item.family.contains("CPU") }

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack {
        Text(item.isActive ? "What to check" : "What to check if this happens again").font(
          .headline)
        Spacer()
        if let reading = item.reading { Text(reading).foregroundStyle(Color.muted) }
      }
      Text(item.guidance).fixedSize(horizontal: false, vertical: true)
      HStack {
        if item.reason == "run", model.sessions.archive.contains(where: { $0.id == item.scopeID }) {
          Button("Review run") {
            model.sessions.agent = nil
            model.sessions.selected = item.scopeID
            model.open(.sessions)
          }
        }
        if item.isActive, !item.stale, item.family == DetectionRule.memory.rawValue,
          let worker = model.workers.live.first(where: { $0.id.key == item.scopeID })
        {
          Button("Inspect process") {
            model.workers.inspected = ProcessTarget(id: worker.id, name: worker.name)
          }
        }
        if item.family == DetectionRule.regression.rawValue, let project = item.projectID,
          let run = model.detection.regressionRun(project: project), item.isActive, !item.stale
        {
          Button("Compare runs") { compare = true }.sheet(isPresented: $compare) {
            CompareRuns(model: model, id: run)
          }
        }
        switch item.family {
        case "volume", "growth", "disk budget", "Run disk budget", "Rapid allocation",
          "Rapid file creation":
          Button("Review storage") { model.open(.storage) }
          Button("Review cleanup") { model.open(.reclaim) }
        case "Unusual upload":
          Button("Inspect network") { model.open(.network) }
        case "Sustained thermal pressure":
          Button("Inspect power") { model.open(.power) }
        case "Workers still running":
          Button("Review workers") { model.open(.reclaim) }
        case "Restart loop":
          Button("Show listening ports") {
            model.listeningOnly = true
            model.open(.processes)
          }
        case "Run regression": EmptyView()
        default:
          Button(isCPU ? "Show busiest processes" : "Show processes") {
            if isCPU { model.processOrder = TableOrder(column: .cpu) }
            model.open(.processes)
          }
        }
        if let root { Button("Open project") { model.open(.projects, root: root) } }
      }.buttonStyle(HWButton())
    }.frame(maxWidth: .infinity, alignment: .leading).panel()
  }
}
