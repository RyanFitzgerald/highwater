import SwiftUI

struct SettingsTitle: View {
  let title: String
  let icon: String
  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: icon).foregroundStyle(Color.current).frame(width: 18)
      Text(title).font(.system(size: 15, weight: .semibold))
    }
  }
}

struct SettingsRow<Control: View>: View {
  let title: String
  let detail: String
  @ViewBuilder var control: () -> Control
  var body: some View {
    HStack(spacing: 18) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title).fontWeight(.medium).lineLimit(2)
        Text(detail).font(.callout).foregroundStyle(Color.muted).fixedSize(
          horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
      control().fixedSize().accessibilityLabel(title)
    }.frame(minHeight: 38)
  }
}

struct SettingsPage: View {
  let model: Monitor
  enum Tab: String, CaseIterable {
    case general = "General"
    case folders = "Monitoring"
    case alerts = "Alerts"
    case privacy = "History & privacy"
    case diagnostics = "Diagnostics"
    case agents = "Agent access"
  }
  @State private var tab: Tab
  init(model: Monitor, initial: Tab = .general) {
    self.model = model
    _tab = State(initialValue: model.agentAccess.pending != nil && !model.demo ? .agents : initial)
  }
  var body: some View {
    let options = Tab.allCases.filter { !model.demo || ($0 != .agents && $0 != .diagnostics) }
    ViewThatFits(in: .horizontal) {
      Segments(options: options.map { ($0, $0.rawValue) }, selection: $tab)
      Picker("Settings", selection: $tab) {
        ForEach(options, id: \.self) { Text($0.rawValue).tag($0) }
      }.fixedSize()
    }
    .onChange(of: model.agentAccess.pending?.id) {
      if model.agentAccess.pending != nil && !model.demo { tab = .agents }
    }
    switch tab {
    case .general:
      GeneralPreferences(model: model)
      HStack {
        if !model.demo {
          Button("Show setup…") { model.quick.setup(model) }
          Button("Try demo") { model.launchDemo() }
        }
        Spacer()
        Button("Quit Highwater") { NSApp.terminate(nil) }.keyboardShortcut("q")
      }.buttonStyle(HWButton())
    case .alerts:
      SafetySettings(model: model)
      NotificationSettings().disabled(model.demo)
      DetectionSettings(model: model).disabled(model.demo)
    case .folders:
      SettingsRow(
        title: "Monitor network traffic",
        detail: "Measure transfer rates for this Mac and its apps."
      ) {
        Toggle(
          "Monitor network traffic",
          isOn: Binding(
            get: { model.transfers.enabled },
            set: { value in Task { await model.transfers.set(value, model: model) } })
        )
        .labelsHidden().toggleStyle(.switch).controlSize(.small)
      }.panel().disabled(model.demo)
      VStack(alignment: .leading, spacing: 14) {
        HStack {
          SettingsTitle(title: "Watched folders", icon: "folder")
          Spacer()
          Button("Add project…") { model.pick() }.buttonStyle(HWButton(primary: true)).disabled(
            model.demo)
        }
        if model.roots.isEmpty {
          Text(
            "Choose a project to track disk growth and process usage. You can also watch shared caches."
          ).foregroundStyle(Color.muted)
        }
        ForEach(model.roots) { root in
          Divider()
          HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
              FolderName(model: model, root: root)
              Text(root.path).lineLimit(1).truncationMode(.middle).foregroundStyle(Color.muted)
                .font(.callout).padding(.leading, 26)
            }
            Spacer()
            Button("Remove…") { model.removal = root }.buttonStyle(HWButton()).disabled(model.demo)
          }
        }
        Divider()
        WatchControls(model: model)
      }.frame(maxWidth: .infinity, alignment: .leading).panel()
    case .agents:
      AgentSettings(model: model)
    case .privacy:
      PrivacyControls(model: model)
    case .diagnostics:
      if !model.demo {
        PowerCostView(model: model)
        Diagnostics(model: model)
      }
    }
  }
}
