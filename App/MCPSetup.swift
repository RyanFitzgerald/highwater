import SwiftUI

struct MCPSetup: View {
  let model: Monitor
  @State private var client = MCPClient.claude
  @State private var plan: MCPPlan?
  @State private var busy = false
  @State private var copied = false
  @State private var problem: String?
  @State private var result: String?
  @State private var backup: URL?
  private var helper: String { model.sessions.helper.path }
  private var available: Bool {
    model.active && !model.demo && !model.benchmark && !model.testing
      && model.sessions.server != nil && model.agentAccess.mode != .off
      && FileManager.default.isExecutableFile(atPath: helper)
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        SettingsTitle(title: "Connect a client", icon: "link")
        Spacer()
        Picker("Client", selection: $client) {
          ForEach(MCPClient.allCases) { item in Text(item.rawValue).tag(item) }
        }.labelsHidden().frame(width: 170).disabled(busy)
          .onChange(of: client) {
            clear()
            copied = false
          }
      }
      Text("User configuration · All projects").font(.callout).foregroundStyle(Color.muted)
      HStack(spacing: 9) {
        Image(systemName: "doc.text").foregroundStyle(Color.muted)
        Text("~/" + client.path).font(.system(.callout, design: .monospaced)).textSelection(
          .enabled
        ).lineLimit(2)
        Spacer(minLength: 0)
      }.padding(11).background(Color.segment, in: RoundedRectangle(cornerRadius: 8))
      if let problem {
        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Color.amber)
          .fixedSize(horizontal: false, vertical: true)
      } else if let result {
        Label(result, systemImage: "checkmark.circle").foregroundStyle(Color.activeText)
        if let backup {
          Button("Reveal backup in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([backup])
          }
          .buttonStyle(.link).help(backup.path)
        }
      } else {
        Text(
          model.agentAccess.mode == .off
            ? "Choose Read only or Review requests to connect. You can still review or remove an existing entry."
            : "Review reads this file only. Highwater shows its own entry and asks before saving."
        )
        .font(.callout).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
      }
      HStack(spacing: 10) {
        Button("Review setup…") { preview() }.buttonStyle(HWButton(primary: true))
          .disabled(busy || model.demo || model.testing || model.benchmark)
        Button(copied ? "Copied" : "Copy config") { copy() }.buttonStyle(HWButton())
          .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
          }
        if busy { ProgressView().controlSize(.small) }
      }
    }.frame(maxWidth: .infinity, alignment: .leading).panel()
      .sheet(item: $plan) { item in
        MCPReview(plan: item, enabled: available) { save(item) }
      }
  }

  private func clear() {
    problem = nil
    result = nil
    backup = nil
  }
  private func copy() {
    do {
      let snippet = try client.snippet(helper: helper)
      NSPasteboard.general.clearContents()
      copied = NSPasteboard.general.setString(snippet, forType: .string)
    } catch { problem = error.localizedDescription }
  }
  private func preview() {
    guard !busy, !model.demo, !model.testing, !model.benchmark else { return }
    clear()
    busy = true
    let target = client
    let path = helper
    let home = FileManager.default.homeDirectoryForCurrentUser
    Task {
      defer { busy = false }
      do {
        plan = try await Task.detached(priority: .userInitiated) {
          try MCPPlan.preview(target, helper: path, home: home)
        }.value
      } catch { problem = error.localizedDescription }
    }
  }
  private func save(_ edit: MCPPlan) {
    plan = nil
    guard !busy, !model.demo, !model.testing, !model.benchmark,
      edit.client == client, edit.action == .installed || available
    else {
      problem = SetupError.inactive.localizedDescription
      return
    }
    busy = true
    Task {
      defer { busy = false }
      do {
        backup = try await Task.detached(priority: .userInitiated) {
          try edit.file.save(edit.proposed)
        }.value
        result =
          edit.action == .installed
          ? "Entry removed. Restart " + client.rawValue + "."
          : "Configuration saved. " + client.instructions
      } catch { problem = error.localizedDescription }
    }
  }
}

struct MCPReview: View {
  let plan: MCPPlan
  let enabled: Bool
  let apply: () -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var removing = false
  private var installed: Bool { plan.action == .installed }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 10) {
        Image(systemName: installed ? "checkmark.circle" : "link").foregroundStyle(Color.current)
        Text(plan.client.rawValue).font(.title2.bold())
        Spacer()
        Text(
          installed ? "Already configured" : plan.action == .update ? "Update path" : "New server"
        )
        .foregroundStyle(Color.muted)
      }
      VStack(alignment: .leading, spacing: 7) {
        Text("User configuration").font(.headline)
        Text(plan.file.url.path).textSelection(.enabled).font(.callout).foregroundStyle(Color.muted)
      }
      VStack(alignment: .leading, spacing: 10) {
        LabeledContent("Server", value: "highwater")
        LabeledContent("Transport", value: "Standard input and output")
        LabeledContent("Argument", value: "mcp")
        Divider()
        Text("Command").foregroundStyle(Color.muted)
        Text(plan.helper).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }.labeledContentStyle(DetailRowStyle()).frame(maxWidth: .infinity, alignment: .leading)
        .padding(14).background(Color.segment, in: RoundedRectangle(cornerRadius: 10))
      if !enabled && !installed {
        Label(
          "Enable agent access and keep Highwater running before you add this server.",
          systemImage: "info.circle"
        ).foregroundStyle(Color.amber)
      } else if installed {
        Text(plan.client.instructions)
      } else {
        Text(
          "This client will start the bundled helper for all projects. If you move Highwater, run setup again to update the path."
        )
      }
      Text(
        plan.file.data == nil
          ? "Highwater will create this file when you confirm."
          : "Close the client before saving. Highwater will keep a private backup beside the original file. Other entries stay in place."
      )
      .font(.callout).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
      HStack {
        if installed {
          Button("Remove entry…") { removing = true }.buttonStyle(.plain).foregroundStyle(
            Color.danger)
        }
        Spacer()
        Button(installed ? "Done" : "Cancel") { dismiss() }.buttonStyle(HWButton())
          .keyboardShortcut(.cancelAction)
        if !installed {
          Button(plan.action.rawValue + " Highwater") { apply() }.buttonStyle(
            HWButton(primary: true)
          ).disabled(!enabled)
        }
      }
    }.frame(width: 478).padding(22).foregroundStyle(Color.ink)
      .alert("Remove Highwater from " + plan.client.rawValue + "?", isPresented: $removing) {
        Button("Remove", role: .destructive) { apply() }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("Only the Highwater server entry in this client will be removed.")
      }
  }
}
