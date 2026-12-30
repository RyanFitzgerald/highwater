import SwiftUI

struct SidebarItem<Accessory: View>: View {
  let icon: String
  let title: String
  var selected = false
  let action: () -> Void
  @ViewBuilder let accessory: () -> Accessory
  @State private var hovered = false
  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) {
        Image(systemName: icon).font(.system(size: 14, weight: .regular)).foregroundStyle(
          selected ? Color.activeText : Color.ink
        ).frame(width: 18)
        Text(title).font(.system(size: 13.5, weight: selected ? .semibold : .medium))
          .foregroundStyle(selected ? Color.activeText : Color.ink)
          .lineLimit(1)
        Spacer(minLength: 2)
        accessory()
      }.padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
        .contentShape(Rectangle())
    }.buttonStyle(.plain).background(
      selected ? Color.selectedRow : hovered ? Color.ink.opacity(0.06) : .clear,
      in: RoundedRectangle(cornerRadius: 8)
    )
    .onHover { hovered = $0 }
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

struct DemoControls: View {
  let model: Monitor
  @State private var visible = false
  var body: some View {
    SidebarItem(
      icon: "play.circle", title: "Demo scenarios", selected: visible, action: { visible.toggle() }
    ) {
      Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold))
        .foregroundStyle(Color.muted)
    }
    .help("Select a demo scenario")
    .popover(isPresented: $visible, arrowEdge: .trailing) {
      VStack(alignment: .leading, spacing: 3) {
        Text("Demo scenarios").font(.headline).foregroundStyle(Color.ink).padding(8)
        ForEach(Scenario.allCases, id: \.self) { scenario in
          SidebarItem(
            icon: scenario.icon, title: scenario.rawValue, selected: scenario == model.scenario,
            action: {
              visible = false
              model.replay(scenario)
            }
          ) {
            if scenario == model.scenario {
              Image(systemName: "checkmark").foregroundStyle(Color.current)
            }
          }
        }
        Divider().padding(5)
        SidebarItem(icon: "xmark.circle", title: "End demo", action: { NSApp.terminate(nil) }) {
          EmptyView()
        }
      }.padding(8).frame(width: 238)
    }
  }
}

extension Scenario {
  var icon: String {
    switch self {
    case .overview: "checkmark.circle"
    case .recovered: "clock.arrow.circlepath"
    case .disk: "doc.text"
    case .memory: "memorychip"
    case .survivors: "terminal"
    case .overlap: "arrow.triangle.branch"
    case .unexplained: "questionmark.circle"
    case .critical: "exclamationmark.circle"
    }
  }
}

struct HWBrand: View {
  var size: CGFloat = 22
  var body: some View {
    HStack(spacing: 5) {
      Image("Emblem").resizable().frame(width: size, height: size).accessibilityHidden(true)
      Text("Highwater").font(.system(size: size + 2, weight: .semibold)).tracking(-0.9)
    }.fixedSize()
  }
}

extension Page {
  var destination: Page {
    switch self {
    case .processes, .network, .power: .apps
    case .sessions: .projects
    default: self
    }
  }
  var heading: String {
    switch destination {
    case .apps: "Activity"
    case .projects: "Workspaces"
    case .incidents: "Timeline"
    default: rawValue
    }
  }
}

struct HWSidebar<ToggleButton: View>: View {
  let model: Monitor
  @Binding var agentSettings: Bool
  let toggle: ToggleButton
  @AppStorage("pinnedProjects") private var savedPins: String?
  @State private var demoPins: String?

  private var pinned: [Root] {
    guard let value = model.demo ? demoPins : savedPins else {
      return Array(model.roots.prefix(3))
    }
    let ids = Set(value.split(separator: ",").map(String.init))
    return model.roots.filter { ids.contains($0.id) }
  }

  private func togglePin(_ root: Root) {
    var ids = Set(pinned.map(\.id))
    if !ids.insert(root.id).inserted { ids.remove(root.id) }
    let value = ids.sorted().joined(separator: ",")
    if model.demo { demoPins = value } else { savedPins = value }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack {
        Spacer()
        toggle
      }
      .frame(height: model.windowDelegate.headerCenter * 2)
      .padding(.trailing, 4)
      HWBrand().padding(.leading, 10).padding(.bottom, 24)
      ScrollView {
        VStack(alignment: .leading, spacing: 2) {
          nav(.overview, "square.grid.2x2")
          nav(.apps, "waveform.path.ecg")
          nav(.projects, "rectangle.split.2x1")
          nav(.incidents, "clock.arrow.circlepath")
          nav(.storage, "internaldrive")
          nav(.reclaim, "square.2.layers.3d")
          if model.roots.isEmpty && !model.demo {
            SidebarItem(icon: "folder.badge.plus", title: "Add project", action: { model.pick() }) {
              EmptyView()
            }
          } else { pins }
        }
      }.scrollIndicators(.automatic)
      if model.demo { DemoControls(model: model) }
      if !model.demo {
        SidebarItem(
          icon: "cable.connector", title: "Agent access",
          selected: model.page == .settings && agentSettings,
          action: {
            agentSettings = true
            model.open(.settings)
          }
        ) {
          if model.agentAccess.pending != nil || model.agentAccess.mode != .off {
            Circle().fill(model.agentAccess.pending == nil ? Color.hwGreen : .amber)
              .frame(width: 7, height: 7)
              .accessibilityLabel(model.agentAccess.pending == nil ? "Enabled" : "Request pending")
          }
        }
      }
      nav(.settings, "slider.horizontal.3")
      Divider().padding(.vertical, 8)
      HStack(spacing: 12) {
        Image(systemName: "laptopcomputer").font(.system(size: 17)).foregroundStyle(Color.muted)
        VStack(alignment: .leading, spacing: 4) {
          Text(model.demo ? "Demo" : "This Mac").font(.system(size: 13, weight: .semibold))
          Text(
            model.demo
              ? model.scenario.rawValue
              : "\(ProcessInfo.processInfo.activeProcessorCount) cores · \(ProcessInfo.processInfo.physicalMemory >> 30) GiB"
          )
          .font(.system(size: 12)).foregroundStyle(Color.muted).lineLimit(1)
        }
      }.padding(.leading, 10).padding(.top, 5)
    }.padding(.horizontal, 13).padding(.bottom, 19).frame(width: 216)
      .background(
        LinearGradient(
          colors: [Color.hwBlue.opacity(0.05), .clear, Color.hwBlue.opacity(0.025)],
          startPoint: .topLeading, endPoint: .bottomTrailing)
      )
      .background(Color.hwSidebar)
      .overlay(alignment: .trailing) { Color.ink.opacity(0.06).frame(width: 1) }
  }

  private func nav(_ page: Page, _ icon: String) -> some View {
    let selected =
      model.page.destination == page && model.selection == nil
      && !(page == .settings && agentSettings)
    return SidebarItem(
      icon: icon, title: page.heading, selected: selected,
      action: {
        agentSettings = false
        if page == .incidents { model.safety.selected = nil }
        model.open(page)
      }
    ) {
      if page == .incidents && !model.safety.active.isEmpty {
        Text(String(model.safety.active.count)).font(.caption.bold())
          .foregroundStyle(model.safety.top?.severity == .critical ? Color.danger : Color.amber)
          .padding(.horizontal, 6).frame(height: 18).background(
            Color.muted.opacity(0.14), in: Capsule())
      }
    }
  }

  private var pins: some View {
    VStack(spacing: 2) {
      HStack {
        Text("Pinned").font(.system(size: 11.5, weight: .semibold))
        Spacer()
        Menu {
          Button("Add project…") { model.pick() }.disabled(model.demo)
          if !model.roots.isEmpty { Divider() }
          ForEach(model.roots) { root in
            Toggle(
              model.title(root),
              isOn: Binding(
                get: { pinned.contains(root) }, set: { _ in togglePin(root) }))
          }
        } label: {
          Image(systemName: "plus").frame(width: 20, height: 22)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
          .accessibilityLabel("Manage pinned projects").help("Manage pinned projects")
      }.foregroundStyle(Color.muted).padding(.leading, 10).padding(.trailing, 6)
        .padding(.top, 19).padding(.bottom, 3)
      ForEach(pinned) { root in
        Button {
          model.open(.projects, root: root)
        } label: {
          FolderName(model: model, root: root).padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        }.buttonStyle(InspectRowStyle())
          .background(model.selection == root.id ? Color.selectedRow : .clear)
          .clipShape(RoundedRectangle(cornerRadius: 8))
          .accessibilityAddTraits(model.selection == root.id ? .isSelected : [])
          .contextMenu {
            Button("Unpin") { togglePin(root) }
            Button("Reveal in Finder") { model.reveal(root) }.disabled(model.demo)
          }
      }
      if pinned.isEmpty && !model.demo {
        SidebarItem(icon: "folder.badge.plus", title: "Add project", action: { model.pick() }) {
          EmptyView()
        }
      }
    }
  }
}
