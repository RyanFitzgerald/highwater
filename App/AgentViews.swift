import HighwaterCore
import InvestigationKit
import ProcessKit
import SwiftUI

extension Monitor {
  func showAgent(_ id: AgentKey?) {
    sessions.selected = nil
    sessions.agent = id
    open(.sessions)
  }
}

func agentRate(_ rate: Int64?) -> String {
  rate.map { Measure.bytes($0) + "/s" } ?? "—"
}

private func memoryDelta(_ value: Int64?) -> String {
  guard let value else { return "—" }
  return (value < 0 ? "−" : value > 0 ? "+" : "") + appBytes(abs(value))
}

extension AgentReading {
  var source: String {
    session.host == session.name ? "Command line" : session.host
  }
  @MainActor func context(_ model: Monitor) -> String {
    let ids = projects
    let names = model.roots.filter { ids.contains($0.id) }.map(model.title)
    guard let first = names.first else { return source }
    return source + " · " + first + (names.count > 1 ? " +\(names.count - 1)" : "")
  }
}

struct AgentLink: View {
  let model: Monitor
  let row: AgentReading
  let title: String
  let value: String
  var body: some View {
    Button {
      model.showAgent(row.id)
    } label: {
      HStack(spacing: 10) {
        Label(title, systemImage: "terminal").foregroundStyle(Color.muted).fixedSize()
        Text(row.session.name).fontWeight(.semibold)
        Text(row.context(model)).foregroundStyle(Color.muted).truncationMode(.middle)
        Spacer(minLength: 0)
        Text("PID " + row.pid).foregroundStyle(Color.muted).fixedSize()
        Text(value).monospacedDigit().fontWeight(.medium).fixedSize()
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted)
      }.lineLimit(1).padding(14)
    }.buttonStyle(InspectRowStyle()).panel(0)
  }
}

struct AgentTable: View {
  let model: Monitor
  var compact = false
  var project: String?
  @State private var showFolders = false
  @State private var folders = [ProcessInstanceID: String]()
  private var lookup: Date? { showFolders && !model.demo ? model.workers.last : nil }
  private var rows: [AgentReading] {
    let list = model.workers.agents.live.filter { row in
      project.map { row.projects.contains($0) } ?? true
    }
    let order = model.sessions.agentOrder
    switch order.column {
    case .cpu: return order.sorted(list) { $0.session.total.cpu }
    case .disk: return order.sorted(list) { $0.writeRate }
    case .change: return order.sorted(list) { $0.change }
    case .name: return order.sorted(list) { $0.session.name }
    default: return order.sorted(list) { $0.session.total.bytes }
    }
  }
  var body: some View {
    @Bindable var sessions = model.sessions
    let list = rows
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Active sessions").font(.title3.bold())
        Text(String(list.count)).foregroundStyle(Color.muted)
        Spacer()
        if compact || project != nil {
          Button("View all sessions ›") { model.showAgent(nil) }.buttonStyle(.link)
        } else if !model.demo && !list.isEmpty {
          Toggle("Working folders", isOn: $showFolders).toggleStyle(.switch).controlSize(.small)
            .help("Show the agent’s current folder name in this view only.")
        }
      }
      if list.isEmpty {
        VStack(spacing: 7) {
          Image(systemName: "terminal").font(.title2).foregroundStyle(Color.current)
          Text(model.workers.last == nil ? "Checking for agents…" : "No running agents detected")
            .font(.headline)
          Text("Launch a tool such as Claude Code or Codex. Highwater detects it automatically.")
            .foregroundStyle(Color.muted).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).panel()
      } else {
        VStack(spacing: 0) {
          HStack(spacing: 10) {
            SortHeader("Agent", .name, $sessions.agentOrder)
            SortHeader("CPU", .cpu, $sessions.agentOrder, 55)
            SortHeader("Memory", .memory, $sessions.agentOrder, 78)
            SortHeader("Change", .change, $sessions.agentOrder, 82)
              .help("Change in memory over the last five minutes or since first observed.")
            SortHeader("Writes", .disk, $sessions.agentOrder, 90)
            Color.clear.frame(width: 10, height: 1)
          }.font(.system(size: 12, weight: .semibold)).frame(height: 34)
            .padding(.horizontal, 14).background(Color.tableHeading)
          ForEach(list.prefix(compact ? 3 : list.count)) { row in
            Divider()
            Button {
              model.showAgent(row.id)
            } label: {
              HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                  HStack(spacing: 5) {
                    Text(row.session.name).fontWeight(.semibold)
                    Text("\(row.session.members.count) processes").font(.caption).foregroundStyle(
                      Color.muted)
                    if !model.demo {
                      Text(
                        Measure.age(
                          Date(timeIntervalSince1970: Double(row.id.instance.startSeconds)),
                          now: row.at)
                      )
                      .font(.caption).foregroundStyle(Color.muted)
                    }
                    if row.partial {
                      Image(systemName: "circle.lefthalf.filled").font(.caption2).foregroundStyle(
                        Color.muted
                      )
                      .help("Some measurements are unavailable. Totals may be incomplete.")
                    }
                  }
                  let context =
                    showFolders
                    ? folders[row.session.id].map { row.source + " · " + $0 } ?? row.context(model)
                    : row.context(model)
                  Text(context).font(.callout).foregroundStyle(Color.muted)
                    .truncationMode(.middle).help(context)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(appCPU(row.session.total.cpu)).frame(width: 55, alignment: .trailing)
                Text(appBytes(row.session.total.bytes)).fontWeight(.medium).frame(
                  width: 78, alignment: .trailing)
                Text(memoryDelta(row.change)).foregroundStyle(
                  (row.change ?? 0) > 0 ? Color.activeText : Color.muted
                )
                .frame(width: 82, alignment: .trailing)
                Text(agentRate(row.writeRate)).frame(width: 90, alignment: .trailing)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted)
                  .frame(width: 10)
              }.lineLimit(1).monospacedDigit().padding(.horizontal, 14).frame(height: 52)
            }.buttonStyle(InspectRowStyle())
          }
        }.panel(0)
        if !compact {
          Text(
            project == nil
              ? "Each row includes one agent and its child processes. A shared server can run several chats. Change shows memory growth or loss over up to 5 minutes."
              : "These agents have processes in this project. Totals include the full session across all projects."
          )
          .font(.callout).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
        }
      }
    }.task(id: lookup) {
      guard lookup != nil else {
        folders = [:]
        return
      }
      let ids = Set(list.map { $0.session.id })
      let identities = model.workers.live.filter { ids.contains($0.id) }.map(\.identity)
      let names = await model.workers.collector.folderLabels(identities)
      guard !Task.isCancelled else { return }
      folders = names
    }
  }
}

private struct AgentTrend: View {
  let row: AgentReading
  private enum Metric: String, CaseIterable {
    case memory = "Memory"
    case cpu = "CPU"
    case writes = "Writes"
  }
  @State private var metric = Metric.memory
  private var series: [HighwaterCore.Reading] {
    switch metric {
    case .memory: row.memory
    case .cpu: row.cpuHundredths
    case .writes: row.writes
    }
  }
  private func format(_ value: Int64) -> String {
    switch metric {
    case .memory: appBytes(value)
    case .cpu: appCPU(Double(value) / 100)
    case .writes: agentRate(value)
    }
  }
  var body: some View {
    let points = series
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Picker("Resource", selection: $metric) {
          ForEach(Metric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).labelsHidden().frame(width: 218)
        Spacer()
        if points.count >= 2, let first = points.first,
          let peak = points.max(by: { $0.bytes < $1.bytes })
        {
          Text(Measure.age(first.date, now: row.at)).foregroundStyle(Color.muted)
          if metric == .memory {
            Text(memoryDelta(row.change)).fontWeight(.semibold)
          }
          Text("Peak " + format(peak.bytes)).foregroundStyle(Color.muted)
            .help(peak.date.formatted(date: .omitted, time: .standard))
        }
      }.monospacedDigit().lineLimit(1)
      if points.count >= 2 {
        Trend(
          points: points, color: metric == .memory ? .lagoon : metric == .cpu ? .current : .violet,
          compact: true)
      } else {
        Text("Waiting for consecutive readings.").foregroundStyle(Color.muted)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).panel()
  }
}

struct AgentDetail: View {
  let model: Monitor
  let key: AgentKey
  @State private var order = TableOrder(column: .memory)
  var body: some View {
    if let row = model.workers.agents.live.first(where: { $0.id == key }) {
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          Label(row.source, systemImage: "terminal").font(.headline)
          if !model.demo {
            let start = Date(timeIntervalSince1970: Double(key.instance.startSeconds))
            Text("Started " + start.formatted(date: .abbreviated, time: .shortened))
              .foregroundStyle(Color.muted)
          }
          Spacer()
          if let run = row.session.runID, model.sessions.archive.contains(where: { $0.id == run }) {
            Button("View tracked run ›") { model.sessions.selected = run }.buttonStyle(.link)
          }
        }
        HStack(spacing: 14) {
          Stat(
            name: "Memory", symbol: "memorychip", value: appBytes(row.session.total.bytes),
            detail: "Physical footprint", color: .lagoon)
          Divider()
          Stat(
            name: "CPU", symbol: "cpu", value: appCPU(row.session.total.cpu),
            detail: "100% per core")
          Divider()
          Stat(
            name: "Disk writes", symbol: "internaldrive", value: agentRate(row.writeRate),
            detail: "Latest interval", color: .violet)
        }.fixedSize(horizontal: false, vertical: true).panel()
        HStack {
          Label("Automatic observation", systemImage: "eye")
          Spacer()
          Text("Peak in view · " + Measure.bytes(row.memory.map(\.bytes).max()))
          Text("· " + String(row.session.members.count) + " processes")
        }.foregroundStyle(Color.muted)
        AgentTrend(row: row)
        ForEach(model.roots.filter { row.projects.contains($0.id) }) { root in
          let count = model.workers.agents.live.filter { $0.projects.contains(root.id) }.count
          Button {
            model.open(.projects, root: root)
          } label: {
            HStack {
              FolderName(model: model, root: root)
              Spacer()
              Text(count == 1 ? "1 agent session" : "\(count) agent sessions").foregroundStyle(
                Color.muted)
              Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted)
            }.padding(13)
          }.buttonStyle(InspectRowStyle()).panel(0)
        }
        Text("Processes · \(row.session.members.count)").font(.title3.bold())
        processes(row)
        if row.partial {
          Label(
            "Some readings are unavailable. Totals may be incomplete.",
            systemImage: "circle.lefthalf.filled"
          )
          .font(.callout).foregroundStyle(Color.muted)
        }
        Text(
          "Disk writes include overwrites. They do not measure folder growth. A shared agent process can serve several chats."
        )
        .font(.callout).foregroundStyle(Color.muted)
      }
    } else {
      ContentUnavailableView(
        "Agent no longer visible", systemImage: "terminal",
        description: Text("The session ended or the process is no longer available."))
      Button("All sessions") { model.sessions.agent = nil }.buttonStyle(HWButton())
    }
  }
  private func members(_ row: AgentReading) -> [AppMember] {
    let members = row.session.members
    switch order.column {
    case .name: return order.sorted(members) { $0.name }
    case .cpu: return order.sorted(members) { $0.cpu }
    case .disk: return order.sorted(members) { row.rates[$0.id] }
    default: return order.sorted(members) { $0.bytes }
    }
  }
  private func processes(_ row: AgentReading) -> some View {
    LazyVStack(spacing: 0) {
      HStack(spacing: 12) {
        SortHeader("Process", .name, $order)
        SortHeader("CPU", .cpu, $order, 65)
        SortHeader("Memory", .memory, $order, 89)
        SortHeader("Writes", .disk, $order, 98)
        Color.clear.frame(width: 10, height: 1)
      }.font(.system(size: 12, weight: .semibold)).frame(height: 34)
        .padding(.horizontal, 14).background(Color.tableHeading)
      ForEach(members(row)) { member in
        Divider()
        Button {
          model.workers.inspected = ProcessTarget(id: member.id, name: member.name)
        } label: {
          HStack(spacing: 12) {
            HStack(spacing: 6) {
              Text(member.name).fontWeight(.medium).truncationMode(.middle)
              if member.id == key.instance {
                Text("Agent").font(.caption).foregroundStyle(Color.activeText)
              }
              Text("PID " + String(member.id.pid)).font(.callout).foregroundStyle(Color.muted)
                .fixedSize()
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(appCPU(member.cpu)).frame(width: 65, alignment: .trailing)
            Text(appBytes(member.bytes)).frame(width: 89, alignment: .trailing)
            Text(agentRate(row.rates[member.id])).frame(width: 98, alignment: .trailing)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted).frame(
              width: 10)
          }.lineLimit(1).monospacedDigit().padding(.horizontal, 14).frame(height: 38)
        }.buttonStyle(InspectRowStyle())
      }
    }.panel(0)
  }
}

struct AgentObservation: View {
  let model: Monitor
  let observation: AgentEvidence
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(
          "Agent observed at " + observation.observedAt.formatted(date: .omitted, time: .standard)
        ).font(.headline)
        Spacer()
        if model.workers.agents.live.contains(where: { $0.id == observation.id }) {
          Button("View session ›") { model.showAgent(observation.id) }.buttonStyle(.link)
        }
      }
      HStack {
        Text(observation.name).fontWeight(.semibold)
        Text(observation.host + " · PID " + String(observation.id.instance.pid)).foregroundStyle(
          Color.muted)
        Spacer()
        Text(observation.metric).fontWeight(.medium).monospacedDigit()
      }
      Text(observation.detail).font(.callout).foregroundStyle(Color.muted)
    }.panel()
  }
}
