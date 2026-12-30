import HighwaterCore
import ProcessKit
import SwiftUI

struct ProcessTarget: Identifiable {
  let id: ProcessInstanceID
  let name: String
  var requiredPorts: [UInt16] = []
}

struct ProcessRow: Identifiable {
  let worker: ProcessSample?
  let member: AppMember?
  let id: ProcessInstanceID
  let name: String
  var project: String? { worker?.projectID ?? member?.project }
  var cpu: Double? { worker?.cpuPercent ?? member?.cpu }
  var bytes: Int64? { worker?.footprintBytes ?? member?.bytes }
  var target: ProcessTarget { ProcessTarget(id: id, name: name) }

  func target(matching ports: [UInt16]) -> ProcessTarget {
    ProcessTarget(id: id, name: name, requiredPorts: ports)
  }

  func matches(_ term: String, ports: [UInt16]) -> Bool {
    guard !term.isEmpty else { return true }
    if term.hasPrefix(":") {
      if term == ":" { return !ports.isEmpty }
      guard let port = UInt16(term.dropFirst()) else { return false }
      return ports.contains(port)
    }
    return name.localizedCaseInsensitiveContains(term) || String(id.pid).contains(term)
      || member?.host.localizedCaseInsensitiveContains(term) == true
      || member?.agent?.localizedCaseInsensitiveContains(term) == true
      || ports.contains { String($0) == term }
  }
}

extension Workers {
  // The agent groups repeat app members. Join only the host groups to the census.
  func processRows(demo: Bool) -> [ProcessRow] {
    let members = applications.apps.flatMap(\.members)
    if demo {
      return members.map { ProcessRow(worker: nil, member: $0, id: $0.id, name: $0.name) }
    }
    let hosts = Dictionary(uniqueKeysWithValues: members.map { ($0.id, $0) })
    return live.map { ProcessRow(worker: $0, member: hosts[$0.id], id: $0.id, name: $0.name) }
  }
}

struct ProcessList: View {
  @Bindable var model: Monitor
  var project: Root?
  var listeningOnly = false
  enum Scope { case all, projects, listening }
  @State private var scope = Scope.all
  @State private var query = ""
  @State private var extraPorts = [ProcessInstanceID: [UInt16]]()
  @State private var queryingPorts = false
  private func lookupDate(listening: Bool) -> Date? {
    project == nil && listening && scope != .projects && !model.demo ? model.workers.last : nil
  }
  private func ports(_ row: ProcessRow) -> [UInt16] {
    if model.demo, row.name == "node" { return [3000] }
    return extraPorts[row.id] ?? row.worker?.listeningPorts ?? []
  }

  private func owner(_ row: ProcessRow) -> String? {
    model.roots.first { $0.id == row.project }.map(model.title) ?? row.member?.host
  }

  private func sorted(_ rows: [ProcessRow], listening: Bool) -> [ProcessRow] {
    let order = model.processOrder
    switch order.column {
    case .name: return order.sorted(rows) { $0.name.lowercased() }
    case .pid: return order.sorted(rows) { $0.id.pid }
    case .owner:
      if listening { return order.sorted(rows) { ports($0).first } }
      return order.sorted(rows) { owner($0)?.lowercased() }
    case .cpu: return order.sorted(rows) { $0.cpu }
    default: return order.sorted(rows) { $0.bytes }
    }
  }

  var body: some View {
    let tick = model.workers.snapshot
    let all = model.workers.processRows(demo: model.demo)
    let request = QuickQuery(query)
    let listening = listeningOnly || scope == .listening || request.needsListeners
    let lookupDate = lookupDate(listening: listening)
    let matches = sorted(
      all.filter { row in
        if let project, row.project != project.id { return false }
        if scope == .projects && row.project == nil { return false }
        if (listeningOnly || scope == .listening) && ports(row).isEmpty { return false }
        if request.portsOnly {
          return request.port.map { ports(row).contains($0) }
            ?? (request.text == ":" && !ports(row).isEmpty)
        }
        if let pid = request.pid {
          return row.id.pid == pid || request.port.map { ports(row).contains($0) } == true
        }
        return row.matches(request.text, ports: ports(row))
      }, listening: listening)
    VStack(alignment: .leading, spacing: 16) {
      if project == nil {
        HStack(spacing: 18) {
          let unknown = model.pressure == "No warning observed"
          Stat(
            name: "Memory pressure", symbol: "memorychip",
            value: unknown ? "No warning" : model.pressure,
            detail: unknown ? "Since monitoring began" : "System signal", color: .lagoon)
          Divider()
          Stat(
            name: "Swap used", symbol: "internaldrive", value: Measure.bytes(tick?.swapUsedBytes),
            detail: tick?.swapTotalBytes.map { Measure.bytes($0) + " total" } ?? "No reading")
          Divider()
          Stat(
            name: "Processes", symbol: "cpu",
            value: tick == nil && !model.demo ? "—" : String(all.count),
            detail: "\(all.filter { $0.project != nil }.count) assigned to projects", color: .violet
          )
        }.fixedSize(horizontal: false, vertical: true).panel()
      }
      ForEach((tick?.duplicateServers ?? []).indices, id: \.self) { idx in
        if let entry = tick?.duplicateServers[idx], project == nil || project?.id == entry.projectID
        {
          Label(
            "Possible duplicate servers · \(entry.name) · Ports \(entry.ports.map(String.init).joined(separator: ", "))",
            systemImage: "exclamationmark.triangle"
          ).foregroundStyle(Color.amber)
        }
      }
      HStack(spacing: 12) {
        if listeningOnly {
          Label("Listening ports", systemImage: "network").font(.headline)
          if queryingPorts { ProgressView().controlSize(.small) }
        } else {
          Segments(
            options: project == nil
              ? [(.all, "All"), (.projects, "Projects"), (.listening, "Listening")]
              : [(.all, "All"), (.listening, "Listening")], selection: $scope)
        }
        Spacer(minLength: 0)
        SearchBox(prompt: "Process, app, PID or :port", text: $query).frame(maxWidth: 238)
      }
      VStack(spacing: 0) {
        HStack(spacing: 12) {
          SortHeader("Process (\(matches.count))", .name, $model.processOrder)
          SortHeader("PID", .pid, $model.processOrder, 54)
          SortHeader(listening ? "Port" : "Project / app", .owner, $model.processOrder, 120)
          SortHeader("CPU", .cpu, $model.processOrder, 60)
          SortHeader("Memory", .memory, $model.processOrder, 91)
        }.font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.muted)
          .frame(height: 34).padding(.horizontal, 16).background(Color.tableHeading)
        if matches.isEmpty {
          let waiting = queryingPorts || (tick == nil && !model.demo)
          let needsProject = scope == .projects && model.roots.allSatisfy(\.shared)
          VStack(spacing: 9) {
            Image(systemName: waiting ? "clock" : needsProject ? "folder" : "magnifyingglass").font(
              .title2
            ).foregroundStyle(Color.muted)
            Text(
              waiting
                ? "Checking processes…"
                : needsProject ? "No watched projects" : "No matching processes"
            ).font(.headline)
            if !waiting {
              Text(
                needsProject
                  ? "Add a project to group processes by working folder."
                  : "Change the search or select All to see more processes."
              ).foregroundStyle(Color.muted)
              if needsProject {
                Button("Add project…") { model.pick() }.buttonStyle(HWButton()).disabled(model.demo)
              }
            }
          }.frame(maxWidth: .infinity, minHeight: 154)
        } else {
          LazyVStack(spacing: 0) {
            ForEach(matches) { row in
              let owner = owner(row) ?? "—"
              Divider()
              Button {
                let matched = request.port.flatMap { ports(row).contains($0) ? [$0] : nil }
                model.workers.inspected = row.target(
                  matching: matched ?? (listening && request.pid == nil ? ports(row) : []))
              } label: {
                HStack(spacing: 12) {
                  HStack(spacing: 9) {
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(
                      Color.muted)
                    Text(row.name).fontWeight(.medium).truncationMode(.middle)
                  }.frame(maxWidth: .infinity, alignment: .leading)
                  Text(String(row.id.pid)).foregroundStyle(Color.muted).frame(
                    width: 54, alignment: .trailing)
                  Text(listening ? ports(row).map { ":\($0)" }.joined(separator: " ") : owner)
                    .foregroundStyle(listening ? Color.activeText : Color.muted).frame(
                      width: 120, alignment: .trailing)
                  Text(appCPU(row.cpu)).frame(width: 60, alignment: .trailing)
                  Text(appBytes(row.bytes)).fontWeight(.medium).frame(
                    width: 91, alignment: .trailing)
                }.lineLimit(1).frame(height: 37).padding(.horizontal, 16)
              }.buttonStyle(InspectRowStyle()).help("Inspect " + row.name)
            }
          }
        }
      }.panel(0)
      Text(
        "CPU uses 100% per core. A dash means no reading."
          + (tick?.censusComplete == false ? " Some processes were unavailable." : "")
      )
      .font(.callout).foregroundStyle(Color.muted)
    }.task(id: lookupDate) {
      guard lookupDate != nil else {
        extraPorts = [:]
        queryingPorts = false
        return
      }
      queryingPorts = true
      let identities = model.workers.live.filter { $0.projectID == nil }.map(\.identity)
      let result = await model.workers.collector.listeners(identities)
      guard !Task.isCancelled else { return }
      extraPorts = result
      queryingPorts = false
    }
  }
}

struct ProcessInspector: View {
  let model: Monitor
  let target: ProcessTarget
  @Environment(\.dismiss) private var dismiss
  @State private var extraPorts: [UInt16]?
  @State private var stop: ManualStopTarget?
  var body: some View {
    let row = model.workers.processRows(demo: model.demo).first { $0.id == target.id }
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Image(systemName: "terminal").foregroundStyle(Color.current).font(.title2)
        Text(target.name).font(.title2.bold()).lineLimit(1).truncationMode(.middle)
        Text("PID " + String(target.id.pid)).foregroundStyle(Color.muted).textSelection(.enabled)
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(HWButton())
      }
      if let row {
        HStack(spacing: 20) {
          Stat(
            name: "Memory", symbol: "memorychip", value: appBytes(row.bytes),
            detail: "Physical footprint", color: .lagoon)
          Divider()
          Stat(name: "CPU", symbol: "cpu", value: appCPU(row.cpu), detail: "100% per core")
          Divider()
          Stat(
            name: "5 min CPU", symbol: "clock", value: appCPU(row.worker?.cpuFiveMinutePercent),
            detail: "Rolling average", color: .violet)
        }.fixedSize(horizontal: false, vertical: true).panel()
        VStack(spacing: 9) {
          if let member = row.member {
            LabeledContent("Application", value: member.host)
            if let root = member.agentRoot,
              let agent = model.workers.agents.live.first(where: { $0.session.id == root })
            {
              LabeledContent("Agent session") {
                Button(agent.session.name + " · PID " + agent.pid + " ›") {
                  dismiss()
                  model.showAgent(agent.id)
                }.buttonStyle(.link)
              }
            } else if let agent = member.agent {
              LabeledContent("Agent", value: agent)
            }
          }
          LabeledContent(
            "Project",
            value: model.roots.first { $0.id == row.project }.map(model.title) ?? "Unassigned")
          if model.demo, row.name == "node" { LabeledContent("Listening ports", value: "3000") }
          if let worker = row.worker {
            Text(worker.explanation).font(.callout).foregroundStyle(Color.muted).frame(
              maxWidth: .infinity, alignment: .trailing)
            Divider()
            LabeledContent(
              "Written since launch",
              value: Measure.bytes(
                worker.diskBytesWritten.map { Int64(clamping: $0) }))
            LabeledContent("Parent PID", value: String(worker.parentPID))
            LabeledContent(
              "Started",
              value: Date(timeIntervalSince1970: Double(worker.id.startSeconds)).formatted())
            let ports = worker.projectID == nil ? extraPorts : worker.listeningPorts
            LabeledContent(
              "Listening ports",
              value: ports?.isEmpty == false
                ? (ports ?? []).map(String.init).joined(separator: ", ") : "—"
            ).lineLimit(2)
            LabeledContent(
              "Deleted files still open", value: Measure.bytes(worker.deletedOpenBytes))
            LabeledContent("Resource coverage", value: worker.resourceCoverage.rawValue.capitalized)
          }
        }.labeledContentStyle(DetailRowStyle()).panel()
        if let worker = row.worker {
          if worker.possibleLeak || worker.fastGrowth {
            Label(
              worker.possibleLeak ? "Possible memory leak" : "Fast memory growth",
              systemImage: "exclamationmark.triangle"
            ).foregroundStyle(Color.amber)
          }
          if worker.minuteLows.count > 1 {
            HStack {
              Text("Memory · one-minute lows").font(.callout).foregroundStyle(Color.muted)
              Spacer()
              Trend(
                points: worker.minuteLows.enumerated().map {
                  Reading(
                    model.clock.addingTimeInterval(
                      Double($0.offset - worker.minuteLows.count) * 60),
                    $0.element)
                }, compact: true
              ).frame(width: 160)
            }
          }
          HStack {
            if model.roots.contains(where: { !$0.shared }) {
              Menu("Assign this instance") {
                ForEach(model.roots.filter { !$0.shared }) { root in
                  Button(model.title(root)) { assign(worker, root.id) }
                }
                Button("Use detected owner") { assign(worker, nil) }
              }.fixedSize()
            }
            Spacer()
            if let selection = ManualStopTarget(worker, ports: target.requiredPorts, model: model) {
              Button {
                stop = selection
              } label: {
                Text("Stop process…").foregroundStyle(Color.danger)
              }.buttonStyle(HWButton())
            }
            Button("Open Activity Monitor") {
              NSWorkspace.shared.open(
                URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
            }.buttonStyle(HWButton())
          }
        }
      } else {
        Label("Highwater can no longer see this process.", systemImage: "info.circle")
          .foregroundStyle(Color.muted)
      }
    }.frame(width: 520).padding(22).foregroundStyle(Color.ink).monospacedDigit()
      .sheet(item: $stop) { ManualStopSheet(model: model, target: $0) }
      .task(id: model.workers.last) {
        guard let worker = row?.worker, worker.projectID == nil else { return }
        let result = await model.workers.collector.listeners([worker.identity])
        if !Task.isCancelled { extraPorts = result[worker.id] }
      }
  }
  private func assign(_ worker: ProcessSample, _ projectID: String?) {
    Task {
      await model.workers.collector.correct(worker.id, projectID: projectID)
      await model.workers.sample(model, force: true)
    }
  }
}
