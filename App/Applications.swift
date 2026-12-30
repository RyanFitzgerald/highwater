import AppKit
import HighwaterCore
import ProcessKit
import SwiftUI

func appBytes(_ bytes: Int64?) -> String {
  guard let bytes else { return "—" }
  if bytes >= 1_000_000_000 { return String(format: "%.2f GB", Double(bytes) / 1e9) }
  if bytes > 0 && bytes < 1_000_000 { return "<1 MB" }
  return String(format: "%.0f MB", Double(bytes) / 1e6)
}

func appCPU(_ value: Double?) -> String {
  guard let value else { return "—" }
  if value > 0 && value < 1 { return "<1%" }
  return percent(value)
}

struct ApplicationIcon: View {
  let app: AppUsage
  var side: CGFloat = 30
  var body: some View {
    Group {
      if let pid = app.pid, let item = NSRunningApplication(processIdentifier: pid),
        item.bundleIdentifier == app.id, let icon = item.icon
      {
        Image(nsImage: icon).resizable().interpolation(.high)
      } else {
        let tint: Color =
          app.name == "Claude Code"
          ? Color.orange
          : app.name == "ChatGPT" ? Color.lagoon : app.name == "Orca" ? Color.ink : Color.current
        let icon =
          app.name == "Orca"
          ? "water.waves" : app.name == "ChatGPT" ? "bubble.left.and.text.bubble.right" : "terminal"
        RoundedRectangle(cornerRadius: side * 0.24).fill(tint.opacity(0.12))
          .overlay(
            Image(systemName: icon).font(.system(size: side * 0.52, weight: .semibold))
              .foregroundStyle(tint))
      }
    }.frame(width: side, height: side).accessibilityHidden(true)
  }
}

struct TopApplications: View {
  let model: Monitor
  var body: some View {
    HStack(spacing: 14) {
      Button {
        model.workers.appSelection = nil
        model.open(.apps)
      } label: {
        HStack(spacing: 6) {
          Text("Apps").font(.headline)
          Image(systemName: "chevron.right").font(.caption.bold())
        }
      }.buttonStyle(.plain).foregroundStyle(Color.activeText)
      ForEach(model.workers.applications.apps.prefix(3)) { app in
        Divider().frame(height: 28)
        Button {
          model.workers.appSelection = app.id
          model.open(.apps)
        } label: {
          HStack(spacing: 8) {
            ApplicationIcon(app: app, side: 26)
            VStack(alignment: .leading, spacing: 2) {
              Text(app.name).fontWeight(.medium).lineLimit(1)
              Text(appBytes(app.total.bytes) + "  ·  " + appCPU(app.total.cpu))
                .foregroundStyle(Color.muted).font(.caption).lineLimit(1)
            }
          }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
      }
    }.panel(13)
  }
}

private struct UsageBar: View {
  let app: AppUsage
  let maximum: Int64
  var body: some View {
    GeometryReader { proxy in
      let scale = proxy.size.width / CGFloat(max(1, maximum))
      HStack(spacing: 0) {
        Color.current.frame(width: scale * CGFloat(app.application.bytes ?? 0))
        Color.lagoon.frame(width: scale * CGFloat(app.agents.bytes ?? 0))
        Color.violet.frame(width: scale * CGFloat(app.terminals.bytes ?? 0))
      }
    }.frame(height: 6).background(Color.muted.opacity(0.11)).clipShape(Capsule())
      .accessibilityHidden(true)
  }
}

struct ApplicationsView: View {
  @Bindable var model: Monitor
  @State private var agents = false
  @State private var query = ""
  private var catalog: ApplicationUsage { model.workers.applications }
  private var entries: [AppUsage] {
    let source = agents ? catalog.agents : catalog.apps
    let hits = source.filter {
      query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
        || $0.members.contains { member in
          String(member.id.pid).contains(query)
            || member.name.localizedCaseInsensitiveContains(query)
            || member.host.localizedCaseInsensitiveContains(query)
            || member.agent?.localizedCaseInsensitiveContains(query) == true
        }
    }
    if !agents && model.appOrder.column == .disk {
      return model.appOrder.sorted(hits) { model.power.activity[$0.id]?.writesPerSecond }
    }
    return model.appOrder.usage(hits, name: \.name, total: \.total)
  }
  private func key(_ label: String, _ color: Color) -> some View {
    HStack(spacing: 6) {
      Circle().fill(color).frame(width: 8, height: 8)
      Text(label).font(.callout).foregroundStyle(Color.muted)
    }
  }
  var body: some View {
    let rows = entries
    let maximum = rows.compactMap(\.total.bytes).max() ?? 1
    let expanded = model.workers.appSelection
    HStack(spacing: 14) {
      Segments(options: [(false, "Apps"), (true, "Agents")], selection: $agents)
        .onChange(of: agents) {
          model.workers.appSelection = nil
          query = ""
        }
      Spacer()
      SearchBox(prompt: "App, agent or PID", text: $query).frame(width: 238)
    }
    if !agents {
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 178), spacing: 13)], spacing: 13) {
        ForEach(HWMetric.allCases) { metric in
          HWStat(model: model, metric: metric)
        }
      }
      HStack(spacing: 16) {
        key("App & helpers", .current)
        key("Agents", .lagoon)
        key("Other terminals", .violet)
        Spacer()
        Text("\(ProcessInfo.processInfo.physicalMemory >> 30) GiB installed").font(.callout)
          .foregroundStyle(Color.muted)
      }
    } else {
      HStack {
        Text("Totals include child processes across apps. The host app also counts these processes.")
          .font(.callout).foregroundStyle(Color.muted)
        Spacer()
        Button("View sessions") { model.showAgent(nil) }.buttonStyle(HWButton()).fixedSize()
      }
    }
    VStack(spacing: 0) {
      HStack {
        Text(agents ? "Observed agents" : "Running apps").font(.headline)
        Spacer()
        Text("100% CPU = one core").foregroundStyle(Color.muted)
      }.padding(.horizontal, 16).frame(height: 44)
      HStack(spacing: 8) {
        SortHeader(agents ? "Agent" : "Application", .name, $model.appOrder)
        SortHeader("Processes", .workers, $model.appOrder, 80)
        SortHeader("CPU", .cpu, $model.appOrder, 60)
        SortHeader("Memory", .memory, $model.appOrder, 86)
        if !agents {
          SortHeader("Writes", .disk, $model.appOrder, 76)
          Text("Memory trend").frame(width: 84).lineLimit(1).minimumScaleFactor(0.8)
        }
      }.font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.muted)
        .frame(height: 34).padding(.horizontal, 16).background(Color.tableHeading)
      if rows.isEmpty {
        ContentUnavailableView(
          query.isEmpty ? (agents ? "No agents detected" : "No apps observed") : "No matches",
          systemImage: agents ? "terminal" : "square.grid.2x2",
          description: Text(
            query.isEmpty
              ? "Highwater updates this list as processes appear."
              : "Try another app or process name.")
        )
        .frame(minHeight: 195)
      }
      ForEach(rows) { app in
        let open = expanded == app.id
        Divider()
        Button {
          model.workers.appSelection = open ? nil : app.id
        } label: {
          HStack(spacing: 8) {
            Image(systemName: open ? "chevron.down" : "chevron.right")
              .font(.system(size: 10, weight: .bold)).foregroundStyle(Color.muted).frame(width: 10)
            ApplicationIcon(app: app)
            VStack(alignment: .leading, spacing: 6) {
              HStack(spacing: 7) {
                Text(app.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                if app.terminalCount > 0 {
                  Text("\(app.terminalCount) PTY" + (app.terminalCount == 1 ? "" : "s")).font(
                    .caption
                  ).foregroundStyle(Color.muted).fixedSize()
                }
              }
              UsageBar(app: app, maximum: maximum)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(String(app.total.count)).frame(width: 80, alignment: .trailing)
            Text(appCPU(app.total.cpu)).frame(width: 60, alignment: .trailing)
            Text(appBytes(app.total.bytes)).fontWeight(.semibold).frame(
              width: 86, alignment: .trailing)
            if !agents {
              let history = model.power.activity[app.id]
              Text(history?.writesPerSecond.map { Measure.bytes($0) + "/s" } ?? "—")
                .frame(width: 76, alignment: .trailing).lineLimit(1).minimumScaleFactor(0.75)
              let points = history?.trend(\.memory) ?? []
              if points.count > 1 {
                HWSparkline(points: points, color: .current).frame(width: 84, height: 28)
              } else { Text("—").foregroundStyle(Color.muted).frame(width: 84) }
            }
          }.frame(height: 56).padding(.horizontal, 16).contentShape(Rectangle())
        }.buttonStyle(InspectRowStyle()).background(open ? Color.current.opacity(0.06) : .clear)
          .accessibilityValue(open ? "Expanded" : "Collapsed")
        if open {
          AppBreakdown(model: model, app: app, agents: agents).id(app.id)
        }
      }
    }.panel(0)
    Text(
      "Physical footprint uses decimal MB and GB. Writes use matched processes. Trends cover up to one hour. A dash means no reading. The app and project views can include the same processes."
    )
    .font(.callout).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
    if model.workers.snapshot?.censusComplete == false {
      Label("Some processes were unavailable. Totals may be low.", systemImage: "info.circle")
        .foregroundStyle(Color.muted)
    }
  }
}

extension TableOrder {
  fileprivate func usage<Row>(_ rows: [Row], name: (Row) -> String, total: (Row) -> ResourceTotal)
    -> [Row]
  {
    switch column {
    case .name: return sorted(rows) { name($0).lowercased() }
    case .workers: return sorted(rows) { total($0).count }
    case .cpu: return sorted(rows) { total($0).cpu }
    default: return sorted(rows) { total($0).bytes }
    }
  }
  fileprivate func members(_ rows: [AppMember]) -> [AppMember] {
    switch column {
    case .name: return sorted(rows) { $0.name.lowercased() }
    case .cpu: return sorted(rows) { $0.cpu }
    case .memory: return sorted(rows) { $0.bytes }
    default: return rows
    }
  }
}

private struct Branch: Identifiable {
  let id: String
  let name: String
  let caption: String
  let members: [AppMember]
  let total: ResourceTotal
}

private struct AppBreakdown: View {
  let model: Monitor
  let app: AppUsage
  let agents: Bool
  @State private var expanded = Set<String>()
  @State private var showFolders = false
  @State private var labels = [ProcessInstanceID: String]()
  private var lookup: Date? { showFolders && !model.demo ? model.workers.last : nil }

  private var branches: [Branch] {
    let groups = Dictionary(grouping: app.members) { worker in
      if agents { return worker.host }
      if let terminal = worker.terminal { return "tty-\(terminal)" }
      if let agent = worker.agent { return "tool-" + agent + "-" + (worker.project ?? "") }
      return "application"
    }
    let rows = groups.map { id, members in
      var titles = Set(members.compactMap(\.project)).compactMap { project in
        model.roots.first { $0.id == project }.map(model.title)
      }.sorted()
      if showFolders && titles.isEmpty {
        var seen = Set<String>()
        titles = members.compactMap { labels[$0.id] }.filter { seen.insert($0).inserted }
      }
      let tools = Set(members.compactMap(\.agent)).sorted().joined(separator: ", ")
      let name: String
      var subtitle = ""
      if agents {
        name = id
        subtitle = titles.joined(separator: ", ")
      } else if let tty = members.first?.terminal {
        let label = "ttys" + String(format: "%03u", tty & 0x00ff_ffff)
        name = titles.first ?? (tools.isEmpty ? "Terminal" : tools)
        subtitle = [label, titles.isEmpty ? "" : tools, titles.dropFirst().joined(separator: ", ")]
          .filter { !$0.isEmpty }.joined(separator: "  ·  ")
      } else {
        name = tools.isEmpty ? "App & helpers" : tools
        subtitle = titles.joined(separator: ", ")
      }
      return Branch(
        id: id, name: name, caption: subtitle, members: members, total: ResourceTotal(members))
    }
    return model.appOrder.usage(rows.sorted { $0.id < $1.id }, name: \.name, total: \.total)
  }
  private func metric(_ name: String, _ value: ResourceTotal, _ tint: Color) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        Circle().fill(tint).frame(width: 8, height: 8)
        Text(name).foregroundStyle(Color.muted).font(.callout)
      }
      Text(value.count == 0 ? "0 MB" : appBytes(value.bytes)).font(
        .system(size: 17, weight: .semibold))
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if !agents {
        HStack {
          metric("App & helpers", app.application, .current)
          metric("Agents", app.agents, .lagoon)
          metric("Other terminals", app.terminals, .violet)
        }.padding(.vertical, 14)
        UsageBar(app: app, maximum: app.total.bytes ?? 1).padding(.bottom, 12)
      }
      if !agents, let history = model.power.activity[app.id] {
        VStack(alignment: .leading, spacing: 3) {
          if let comparison = history.versionComparison {
            Text(comparison)
            Text("Workloads can differ between versions.")
          } else if let version = history.currentVersion {
            Text("Version " + version)
            Text("CPU comparison needs at least one minute of readings for each of two versions.")
          } else {
            Text("No app version recorded for this launch.")
          }
        }.font(.callout).foregroundStyle(Color.muted).padding(.bottom, 8)
        HStack {
          Text("Helpers · last hour").foregroundStyle(Color.muted)
          Spacer()
          let points = history.trend(\.helpers)
          if let peak = points.map(\.bytes).max() {
            Text("Peak " + appBytes(peak))
            HWSparkline(points: points, color: .lagoon).frame(width: 96, height: 24)
          } else { Text("No helper readings") }
        }.padding(.bottom, 10)
      }
      if !model.demo && app.members.contains(where: { $0.terminal != nil || $0.agent != nil }) {
        HStack {
          Text("Show working folder names").foregroundStyle(Color.muted)
          Spacer()
          Toggle("Show working folder names", isOn: $showFolders).toggleStyle(.switch).controlSize(
            .small
          ).labelsHidden()
        }.font(.callout).padding(.vertical, 10)
          .help(
            "Show the current folder name for terminal and agent processes in this view only. Highwater never sends these names to MCP."
          )
      }
      ForEach(branches) { group in
        Divider()
        let open = expanded.contains(group.id)
        Button {
          if open { expanded.remove(group.id) } else { expanded.insert(group.id) }
        } label: {
          HStack(spacing: 12) {
            Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption.bold())
              .foregroundStyle(Color.muted).frame(width: 12)
            Text(group.name).fontWeight(.medium).lineLimit(1)
            Text(group.caption).foregroundStyle(Color.muted).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(String(group.total.count)).foregroundStyle(Color.muted).frame(
              width: 80, alignment: .trailing)
            Text(appCPU(group.total.cpu)).frame(width: 60, alignment: .trailing)
            Text(appBytes(group.total.bytes)).frame(width: 91, alignment: .trailing)
          }.frame(height: 35).contentShape(Rectangle())
        }.buttonStyle(InspectRowStyle()).accessibilityValue(open ? "Expanded" : "Collapsed")
        if open {
          ForEach(model.appOrder.members(group.members)) { member in
            Button {
              model.workers.inspected = ProcessTarget(id: member.id, name: member.name)
            } label: {
              HStack(spacing: 12) {
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(
                  Color.muted
                ).frame(width: 12)
                Text(member.name).lineLimit(1).truncationMode(.middle)
                Text("PID " + String(member.id.pid)).foregroundStyle(Color.muted)
                Spacer()
                Text(appCPU(member.cpu)).frame(width: 60, alignment: .trailing)
                Text(appBytes(member.bytes)).frame(width: 91, alignment: .trailing)
              }.padding(.leading, 24).frame(height: 34).font(.callout)
            }.buttonStyle(InspectRowStyle()).help("Inspect " + member.name)
          }
        }
      }
      if app.total.partial {
        Text("Some readings are missing. Totals include the available values.").font(.caption)
          .foregroundStyle(Color.muted).padding(.top, 8)
      }
      if app.members.contains(where: \.viaTerminal) {
        Text(
          "Highwater uses local terminal devices to estimate which app owns each terminal."
        )
        .font(.caption).foregroundStyle(Color.muted).padding(.top, 8)
      }
    }.padding(.leading, 38).padding(.trailing, 16).padding(.bottom, 12)
      .task(id: lookup) {
        guard lookup != nil else {
          labels = [:]
          return
        }
        let ids = Set(app.members.filter { $0.terminal != nil || $0.agent != nil }.map(\.id))
        let identities = model.workers.live.filter { ids.contains($0.id) }.map(\.identity)
        let names = await model.workers.collector.folderLabels(identities)
        guard !Task.isCancelled else { return }
        labels = names
      }
  }
}
