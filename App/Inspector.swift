import HighwaterCore
import InvestigationKit
import ProcessKit
import SwiftUI

struct Inspector: View {
  @Bindable var model: Monitor
  @State var agentSettings = false
  @State var tracked = false
  @State var query = ""
  @State var showSide = true
  var body: some View {
    HStack(spacing: 0) {
      if showSide {
        HWSidebar(model: model, agentSettings: $agentSettings, toggle: sidebarButton)
      }
      VStack(spacing: 0) {
        header
        content
      }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.hwBackground)
        .onChange(of: model.page) { _, page in
          if page != .settings { agentSettings = false }
          if page != .processes { model.listeningOnly = false }
          if page != .sessions { tracked = false }
        }
    }.ignoresSafeArea().foregroundStyle(Color.ink).monospacedDigit().tint(Color.current)
      .sheet(item: $model.workers.inspected) { target in
        ProcessInspector(model: model, target: target)
      }
      .alert("Allow Highwater notifications?", isPresented: $model.safety.prompt) {
        Button("Continue") { model.safety.enable(true) }
        Button("In app only", role: .cancel) { model.safety.enable(false) }
      } message: {
        Text("See warnings while the inspector is closed. You can change this in Settings.")
      }
      .sheet(
        isPresented: Binding(
          get: { !model.safety.workspace.isEmpty }, set: { if !$0 { model.safety.workspace = [] } })
      ) { WorkspaceSheet(model: model) }
      .alert(
        "Remove this project and its history?",
        isPresented: Binding(
          get: { model.removal != nil }, set: { if !$0 { model.removal = nil } }),
        presenting: model.removal
      ) { root in
        Button("Remove", role: .destructive) { model.remove(root) }
        Button("Cancel", role: .cancel) {}
      } message: { root in
        Text(
          "Highwater will stop watching \(root.name). All files in the folder will stay in place.")
      }
  }
  private var header: some View {
    HStack(spacing: 13) {
      if !showSide { sidebarButton }
      if model.page == .sessions, let key = model.sessions.agent {
        Button("Sessions") { model.sessions.agent = nil }.buttonStyle(.link)
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted)
        let agent = model.workers.agents.live.first { $0.id == key }
        Text((agent?.session.name ?? "Agent") + " · PID " + String(key.instance.pid))
          .font(.title2.bold()).lineLimit(1)
        Spacer()
      } else if model.page == .sessions, let session = model.sessions.selectedRecord {
        Button("‹  Tracked runs") {
          tracked = true
          model.sessions.selected = nil
        }.buttonStyle(.plain)
          .foregroundStyle(Color.muted)
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted)
        Text(
          session.label + " · Run "
            + String(
              model.sessions.archive.reversed().firstIndex(where: { $0.id == session.id }).map {
                model.sessions.archive.distance(
                  from: $0.base, to: model.sessions.archive.endIndex) + 1
              } ?? 1)
        ).font(.system(size: 20, weight: .bold))
        Spacer()
        Button {
          model.sessions.preview = true
        } label: {
          Label("Copy for Codex", systemImage: "doc.on.doc")
        }.buttonStyle(HWButton(primary: true))
      } else {
        if let root = model.focused {
          Button("Projects") { model.selection = nil }.buttonStyle(.link).fixedSize()
          Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted)
          Text(model.title(root)).font(.title2.bold()).lineLimit(1).truncationMode(.middle)
            .help(model.title(root))
        } else {
          Text(model.page == .settings && agentSettings ? "Agent access" : model.page.heading)
            .font(.system(size: 25, weight: .bold)).tracking(-0.8).lineLimit(1)
            .minimumScaleFactor(0.8)
          if model.page == .overview { HWHealth(model: model) }
        }
        Spacer(minLength: 0)
        headerControls
      }
    }.frame(height: 78)
      .padding(.horizontal, 26).padding(
        .leading, showSide ? 0 : model.windowDelegate.controlsWidth)
  }
  private var content: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        subnavigation
        if model.agentAccess.pending != nil && model.page != .settings {
          Button("Review agent request…") { model.open(.settings) }
        }
        if model.safety.failed {
          Label(
            "History unavailable. Live measurements continue.",
            systemImage: "exclamationmark.triangle")
        }
        if let message = model.message {
          HStack {
            Label(message, systemImage: "exclamationmark.triangle")
            Spacer()
            Button("Dismiss") { model.message = nil }
          }.panel()
        }
        pageContent
      }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 26).padding(
        .bottom, 24)
    }.id(
      model.page == .sessions
        ? model.sessions.agent?.instance.key ?? model.sessions.selected ?? "sessions"
        : model.selection ?? model.page.rawValue)
  }
  @ViewBuilder private var pageContent: some View {
    if let root = model.focused {
      project(root)
    } else {
      switch model.page {
      case .overview:
        FlightAwayBanner(model: model)
        HWOverview(model: model)
      case .power: PowerView(model: model)
      case .reclaim: ReclaimView(model: model)
      case .projects: projectList
      case .sessions:
        if model.sessions.agent != nil || model.sessions.selectedRecord != nil {
          RunList(model: model)
        } else if tracked {
          RunList(model: model, trackedOnly: true)
        } else {
          AgentTable(model: model)
        }
      case .apps: ApplicationsView(model: model)
      case .processes: ProcessList(model: model, listeningOnly: model.listeningOnly).id(model.listeningOnly)
      case .storage: storage
      case .network: NetworkView(model: model)
      case .incidents: IncidentList(model: model)
      case .settings:
        if agentSettings { AgentSettings(model: model) } else { SettingsPage(model: model) }
      }
    }
  }
  var sidebarButton: some View {
    Button {
      showSide.toggle()
    } label: {
      Image(systemName: "sidebar.left").font(.system(size: 15)).frame(width: 26, height: 28)
        .contentShape(Rectangle())
    }.buttonStyle(.plain).foregroundStyle(Color.muted).help("Toggle sidebar").accessibilityLabel(
      "Toggle sidebar"
    ).keyboardShortcut("s", modifiers: [.control, .command])
  }
  @ViewBuilder private var headerControls: some View {
    Button {
      model.quick.show(model)
    } label: {
      Image(systemName: "magnifyingglass").font(.system(size: 15))
        .frame(width: 28, height: 28).contentShape(Rectangle())
    }.buttonStyle(.plain).foregroundStyle(Color.muted)
      .keyboardShortcut("k").accessibilityLabel("Quick search").help("Quick search (⌘K)")
    if model.page != .settings && model.page != .reclaim {
      Divider().frame(height: 18)
      if model.page.destination == .projects && model.focused == nil {
        Button {
          model.pick()
        } label: {
          Label("Add project", systemImage: "plus")
        }
        .disabled(model.demo).buttonStyle(HWButton(primary: true)).fixedSize()
      } else if model.page != .incidents {
        HWRange(model: model)
      }
      if model.page.destination == .apps {
        Button {
          Task { await model.workers.sample(model, force: true) }
        } label: {
          Label("Refresh", systemImage: "arrow.clockwise")
        }.buttonStyle(HWButton()).disabled(model.demo || model.workers.sampling)
          .help("Refresh processes").keyboardShortcut("r")
      } else {
        MarkButton(model: model).buttonStyle(HWButton()).fixedSize()
      }
    }
  }

  private enum Tab: String, CaseIterable {
    case apps = "Apps"
    case processes = "Processes"
    case ports = "Listening ports"
    case network = "Network"
    case power = "Power"
    case projects = "Projects"
    case agents = "Agent sessions"
    case runs = "Tracked runs"
  }

  private var tab: Tab {
    switch model.page {
    case .apps: .apps
    case .processes: model.listeningOnly ? .ports : .processes
    case .power: .power
    case .network: .network
    case .sessions: tracked ? .runs : .agents
    default: .projects
    }
  }

  private func select(_ tab: Tab) {
    switch tab {
    case .apps: model.open(.apps)
    case .processes, .ports:
      model.listeningOnly = tab == .ports
      model.open(.processes)
    case .network: model.open(.network)
    case .power: model.open(.power)
    case .projects: model.open(.projects)
    case .agents, .runs:
      tracked = tab == .runs
      model.sessions.selected = nil
      model.open(.sessions)
    }
  }

  @ViewBuilder private var subnavigation: some View {
    let activity = model.page.destination == .apps
    let detail =
      model.page == .sessions
      && (model.sessions.agent != nil || model.sessions.selectedRecord != nil)
    if activity || (model.page.destination == .projects && model.focused == nil && !detail) {
      let options: [Tab] =
        activity
        ? [.apps, .processes, .ports, .network, .power]
        : [.projects, .agents, .runs]
      HStack {
        Segments(
          options: options.map { ($0, $0.rawValue) },
          selection: Binding(get: { tab }, set: select))
        Spacer(minLength: 0)
        if !activity { HWRange(model: model) }
      }
    }
  }

  @ViewBuilder var projectList: some View {
    if model.page == .projects && !model.roots.isEmpty { WatchControls(model: model) }
    if model.roots.isEmpty {
      VStack(spacing: 16) {
        Image("Product").resizable().frame(width: 74, height: 74)
        Text("Watch your first project").font(.system(size: 23, weight: .bold)).tracking(-0.4)
        Text(
          "Choose a folder to see what grows on disk and which workers use memory and CPU. File contents stay private."
        )
        .multilineTextAlignment(.center).lineSpacing(3).foregroundStyle(Color.muted).frame(
          maxWidth: 390
        ).fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 10) {
          Button {
            model.launchDemo()
          } label: {
            Label("Try demo", systemImage: "play.circle")
          }.buttonStyle(HWButton())
          Button {
            model.pick()
          } label: {
            Label("Add project", systemImage: "folder.badge.plus")
          }.buttonStyle(HWButton(primary: true))
        }.padding(.vertical, 6)
        Divider().frame(width: 330)
        WatchControls(model: model).controlSize(.small)
      }.frame(maxWidth: .infinity, minHeight: 360).panel()
    } else {
      HStack {
        Text("Watched projects").font(.system(size: 16, weight: .semibold))
        Spacer()
        SearchBox(prompt: "Find a project", text: $query).frame(width: 202)
      }
      ProjectTable(model: model, query: query, order: $model.projectOrder)
    }
  }
  @ViewBuilder func project(_ root: Root) -> some View {
    let state = model.states[root.id]
    HStack {
      VStack(alignment: .leading, spacing: 5) {
        Text(root.path).lineLimit(1).truncationMode(.middle).help(root.path)
        Text(state?.indexSummary ?? "Scanning…").foregroundStyle(Color.muted)
        if let date = state?.updated {
          Text("Last update \(date.formatted())").font(.callout).foregroundStyle(Color.muted)
        }
        if let reason = state?.reason { Text(reason).foregroundStyle(.orange) }
      }
      Spacer()
      Button("Reveal in Finder") { model.reveal(root) }.disabled(model.demo)
      Button("Remove…") { model.removal = root }.disabled(model.demo)
    }.buttonStyle(HWButton()).panel()
    ProjectDisk(model: model, root: root, state: state ?? ProjectState()) { select(.ports) }
    if let state, state.available {
      let files = state.netFiles(since: model.clock.addingTimeInterval(-60))
      if files >= 100 {
        Label(
          "File burst · Net increase of \(files) files in one minute", systemImage: "doc.on.doc"
        ).foregroundStyle(Color.amber).panel()
      }
      if !state.largeFiles.isEmpty {
        VStack(alignment: .leading, spacing: 10) {
          Text(
            "Large files · " + (state.largeFileFolder.isEmpty ? root.name : state.largeFileFolder)
          ).font(.headline)
          ForEach(state.largeFiles.prefix(5), id: \.name) { entry in
            HStack {
              Text(entry.name).lineLimit(1).truncationMode(.middle)
              Spacer()
              Text(Measure.bytes(entry.bytes))
              Text(Measure.bytes(entry.deltaBytes, signed: true)).foregroundStyle(Color.muted)
                .frame(width: 108, alignment: .trailing)
            }
          }
        }.panel()
      }
    }
    if model.workers.agents.live.contains(where: { $0.projects.contains(root.id) }) {
      AgentTable(model: model, project: root.id)
    }
    ProjectControls(model: model, root: root)
    InvestigationPanel(model: model, root: root)
    if !root.shared && !model.demo { ProcessList(model: model, project: root) }
  }
  @ViewBuilder var storage: some View {
    if model.safety.volumes.isEmpty {
      Label("Waiting for disk capacity…", systemImage: "internaldrive").foregroundStyle(Color.muted)
    }
    ForEach(model.safety.volumes, id: \.id) { volume in
      VolumePanel(model: model, volume: volume)
    }
    if !model.demo {
      if let writer = model.workers.agents.live.max(by: {
        ($0.writeRate ?? 0) < ($1.writeRate ?? 0)
      }),
        let rate = writer.writeRate, rate > 0
      {
        AgentLink(model: model, row: writer, title: "Top agent writer", value: agentRate(rate))
          .help("Recent disk writes can include overwrites and writes to other volumes.")
      }
      StorageExplorer(scan: model.storageAnalysis)
      CacheCheck(model: model)
    }
    if !model.demo && !model.roots.isEmpty {
      DeveloperStorageView(
        roots: model.roots.map { root in
          var exclusions = root.exclusions
          if Measure.contains(model.support.path, root: root.path) {
            exclusions.append(String(model.support.path.dropFirst(root.path.count + 1)))
          }
          return StorageRoot(
            id: root.id, path: root.path, bytes: model.states[root.id]?.total, shared: root.shared,
            exclusions: exclusions)
        })
    }
    if model.roots.isEmpty {
      HStack {
        VStack(alignment: .leading, spacing: 5) {
          Text("Track folder changes").font(.headline)
          Text("Watch a project to see which folders grow over time.").foregroundStyle(Color.muted)
        }
        Spacer()
        Button("Add project…") { model.pick() }.buttonStyle(HWButton())
      }.panel()
    } else {
      Text("Folder changes").font(.title3.bold())
      Text("Allocation is an estimate. A copy can share disk space with the original.")
        .foregroundStyle(Color.muted)
      StorageChanges(model: model)
    }
  }
}
