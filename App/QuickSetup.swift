import SwiftUI
import UniformTypeIdentifiers

struct QuickSetup: View {
  let model: Monitor
  @State private var folder: URL?
  @State private var choosing = false
  @State private var network: Bool
  @State private var agents: Bool

  init(model: Monitor) {
    self.model = model
    _network = State(initialValue: model.transfers.enabled)
    _agents = State(initialValue: model.agentAccess.mode != .off)
  }

  var body: some View {
    VStack(spacing: 16) {
      Image("Emblem").resizable().frame(width: 60, height: 60)
        .accessibilityHidden(true)
      Text("Monitor your Mac").font(.system(size: 24, weight: .bold))
      Text("See what uses memory, CPU and disk space.\nHighwater can start without a project.")
        .multilineTextAlignment(.center).foregroundStyle(Color.muted)
      VStack(spacing: 10) {
        row("desktopcomputer", "Mac activity", "Start with local measurements.") {
          Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(Color.activeText)
        }
        Divider()
        row(
          "folder", "Project changes",
          folder?.lastPathComponent ?? "Choose a folder to track disk growth."
        ) {
          if folder != nil {
            Button("Remove") { folder = nil }.buttonStyle(HWButton())
          } else {
            Button("Add folder…") { choosing = true }.buttonStyle(HWButton())
          }
        }
        Divider()
        row("network", "Network traffic", "Measure transfer rates by app.") {
          Toggle("Network traffic", isOn: $network).labelsHidden()
        }
        Divider()
        row(
          "terminal", "Agent access",
          agents
            ? "Local MCP clients can read measurements and send them to their providers."
            : "Keep MCP off until you connect a client."
        ) {
          Toggle("Agent access", isOn: $agents).labelsHidden()
        }
      }.panel().toggleStyle(.switch).controlSize(.small)
      Label(
        "Highwater stores measurements on this Mac. It does not read prompts, file contents or shell history.",
        systemImage: "lock"
      )
      .font(.callout).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
      HStack {
        Button("Try demo") { model.launchDemo() }.buttonStyle(HWButton())
        Spacer()
        Button("Start monitoring") { finish() }.buttonStyle(HWButton(primary: true))
          .keyboardShortcut(.defaultAction)
      }
    }.padding(22).frame(width: 530)
      .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
        if case .success(let url) = result { folder = url }
      }
      .onExitCommand { model.quick.sheet = nil }
  }

  private func row<Content: View>(
    _ icon: String, _ title: String, _ detail: String,
    @ViewBuilder control: @escaping () -> Content
  ) -> some View {
    HStack(spacing: 12) {
      Image(systemName: icon).font(.title3).foregroundStyle(Color.current).frame(width: 22)
      SettingsRow(title: title, detail: detail, control: control)
    }
  }

  private func finish() {
    UserDefaults.standard.set(true, forKey: "didFinishSetup")
    if network != model.transfers.enabled {
      Task { await model.transfers.set(network, model: model) }
    }
    if agents != (model.agentAccess.mode != .off) {
      model.agentAccess.configure(agents ? .read : .off, save: true)
    }
    let selected = folder
    model.quick.afterDismiss = { [weak model] in
      model?.open(.overview)
      if let selected { model?.add(selected) }
    }
    model.quick.sheet = nil
  }
}
