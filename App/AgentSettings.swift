import AppKit
import HighwaterCore
import RunKit
import SwiftUI

struct AgentSettings: View {
  let model: Monitor
  private var access: AgentAccess { model.agentAccess }
  private enum Tab: String, CaseIterable {
    case permissions = "Permissions"
    case capacity = "Capacity"
    case requests = "Requests"
    case history = "History"
  }
  @State private var tab = Tab.permissions
  @State private var preview = false
  @State private var grant: AgentAccess.Grant?

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack {
        tabs
        Spacer()
        previewButton
      }
      VStack(alignment: .leading) {
        tabs
        previewButton
      }
    }
    .sheet(isPresented: $preview) { ResponsePreview(model: model) }
    .sheet(item: $grant) { value in TrustEditor(model: model, value: value) }
    .onChange(of: access.pending?.id) {
      if access.pending != nil { tab = .requests }
    }
    if let request = access.pending { review(request) }
    switch tab {
    case .permissions:
      permissions
      if access.pending == nil { MCPSetup(model: model) }
    case .capacity: capacity
    case .requests:
      if access.pending == nil {
        Label("No requests waiting for review", systemImage: "checkmark.circle").panel()
      }
      trust
    case .history: history
    }
  }

  private var tabs: some View {
    Segments(options: Tab.allCases.map { ($0, $0.rawValue) }, selection: $tab)
  }

  private var previewButton: some View {
    Button {
      preview = true
    } label: {
      Label("Preview shared data", systemImage: "eye")
    }
    .buttonStyle(HWButton()).disabled(access.mode == .off)
  }

  private var permissions: some View {
    @Bindable var bind = access
    return VStack(alignment: .leading, spacing: 14) {
      HStack {
        SettingsTitle(title: "Local MCP server", icon: "terminal")
        Spacer()
        Image(systemName: "circle.fill").font(.system(size: 7)).foregroundStyle(
          model.sessions.server == nil ? Color.amber : Color.lagoon)
        Text(model.sessions.server == nil ? "Service unavailable" : "Local service")
          .foregroundStyle(Color.muted)
      }
      Divider()
      ViewThatFits(in: .horizontal) {
        HStack {
          Text("Access level").fontWeight(.medium)
          Spacer()
          modes
        }
        modes
      }
      Text(
        "Local clients on this Mac account can send shared data to their provider. Highwater excludes paths, commands and file contents."
      )
      .foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
      if access.mode != .off {
        Divider()
        SettingsRow(
          title: "App and agent names",
          detail: "Include names and app totals until Highwater quits."
        ) {
          Toggle("Share names", isOn: $bind.shareApps).labelsHidden()
        }
        Divider()
        SettingsRow(
          title: "Network totals", detail: "Share byte counts if network monitoring is active."
        ) {
          Toggle("Share traffic", isOn: $bind.shareTraffic).labelsHidden()
        }
        if access.mode == .review {
          Divider()
          SettingsRow(
            title: "Trusted actions",
            detail: "Only a verified run can receive temporary permission."
          ) {
            Button("Review grants") { tab = .requests }.buttonStyle(HWButton())
          }
        }
        if let date = access.lastAccess {
          Label(
            "Last request \(date.formatted(date:.abbreviated,time:.standard))", systemImage: "clock"
          ).foregroundStyle(Color.muted)
        }
        if !model.roots.isEmpty {
          DisclosureGroup("Project IDs") {
            ForEach(model.roots) { root in
              HStack {
                Text(model.title(root)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(root.id).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
              }
            }
          }
        }
      }
    }.toggleStyle(.switch).controlSize(.small).frame(maxWidth: .infinity, alignment: .leading)
      .panel()
  }
  private var modes: some View {
    Segments(
      options: AgentAccess.Mode.allCases.map { ($0, $0.rawValue) },
      selection: Binding(get: { access.mode }, set: { access.configure($0, save: true) }))
  }

  private func detail(_ proposal: AgentAccess.Proposal) -> String {
    let request = proposal.request
    let root = model.roots.first { $0.id == request.project }
    let name = root.map(model.title) ?? "Removed project"
    let run = model.sessions.rows.first { $0.id == request.session }
    func old(_ bytes: Int64?) -> String { bytes == nil ? "no limit" : Measure.bytes(bytes) }
    let session = String((request.session ?? "").prefix(8))
    switch request.action {
    case .stop: return access.stopDescription(request, model: model)
    case .watch: return "Select a folder to monitor in Finder."
    case .mark: return "Replace your current checkpoint with the latest measurements."
    case .memory:
      return
        "Change the memory budget for \(name) from \(old(root?.memoryLimit)) to \(request.gib ?? 0) GiB."
    case .disk:
      return
        "Change the disk growth budget for \(name) from \(old(root?.diskLimit)) to \(request.gib ?? 0) GiB. Measure growth from the current size."
    case .checkpoint: return "Record a checkpoint for run \(session). Your own mark stays in place."
    case .runMemory:
      return
        "Change the memory warning for run \(session) from \(old(run?.memoryLimitBytes)) to \(Measure.bytes(request.memoryBytes))."
    case .runDisk:
      return
        "Change the disk growth warning for run \(session) from \(old(run?.diskLimitBytes)) to \(Measure.bytes(request.diskBytes))."
    case nil:
      switch request.tool {
      case .reserve:
        let prior = access.plan.claims.first {
          $0.id == request.reservationID && $0.owner == request.clientID
        }
        let verb = prior.map { "Renew \($0.id.prefix(8)) from \($0.workers) slots to" } ?? "Reserve"
        return
          "\(verb) \(request.workers ?? 0) slots for \(request.ttlSeconds ?? 120) seconds. Memory \(Measure.bytes(request.memoryBytes ?? prior?.memory ?? 0)) · Disk \(Measure.bytes(request.diskBytes ?? prior?.disk ?? 0))"
      case .release: return "Release reservation \((request.reservationID ?? "").prefix(8))."
      default: return "Open Reclaim for local review. No files or workers will change."
      }
    }
  }

  private func review(_ proposal: AgentAccess.Proposal) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        SettingsTitle(title: "Review agent request", icon: "person.crop.circle.badge.questionmark")
        if !access.waiting.isEmpty {
          Text("\(access.waiting.count) more waiting").foregroundStyle(Color.muted)
        }
        Spacer()
        Text(
          "Expires in \(max(0, Int(300 - ProcessInfo.processInfo.systemUptime + proposal.created))) s"
        ).foregroundStyle(Color.amber)
          .id(model.clock)
      }
      if let run = proposal.request.verifiedRunID {
        Text("Verified run \(run.prefix(8))").foregroundStyle(Color.lagoon)
      } else {
        Text("Local client · No verified run").foregroundStyle(Color.muted)
      }
      Text(detail(proposal)).fixedSize(horizontal: false, vertical: true)
      if let root = model.roots.first(where: { $0.id == proposal.request.project }) {
        Text(root.path).font(.callout).foregroundStyle(Color.muted).textSelection(.enabled)
      }
      HStack {
        if let verified = access.binding(proposal.request, model: model) {
          Button("Trust this run…") { grant = verified }.buttonStyle(HWButton())
        }
        Spacer()
        Button("Decline") { if access.pending?.id == proposal.id { access.discard() } }.buttonStyle(
          HWButton())
        Button(proposal.request.action == .stop ? "Review worker…" : "Approve once") {
          access.approve(proposal.id, model: model)
        }.buttonStyle(HWButton(primary: true))
      }
    }.frame(maxWidth: .infinity, alignment: .leading).panel()
  }

  private var trust: some View {
    VStack(alignment: .leading, spacing: 12) {
      SettingsTitle(title: "Trusted runs", icon: "checkmark.shield")
      Text(
        "Use a dedicated helper for one tracked run. Set permissions from a verified request. Grants expire at run exit, disconnect, sleep or restart."
      ).foregroundStyle(Color.muted)
      ForEach(access.grants.values.sorted { $0.run < $1.run }) { item in
        HStack {
          Text("Run \(item.run.prefix(8))")
          Spacer()
          Button("Edit…") { grant = item }
          Button("Revoke") { access.revoke(item.id) }
        }.buttonStyle(HWButton())
      }
    }.frame(maxWidth: .infinity, alignment: .leading).panel()
  }

  private var capacity: some View {
    let advice = access.plan.advise(AgentRequest(tool: .capacity), load: model.currentLoad)
    return VStack(alignment: .leading, spacing: 16) {
      SettingsTitle(title: "Agent capacity", icon: "gauge.with.dots.needle.50percent")
      HStack {
        Text("\(advice.count)").font(.largeTitle.bold()).monospacedDigit().foregroundStyle(
          Color.current)
        Text("recommended workers")
        Spacer()
        Text("\(access.plan.used) of \(access.plan.limit) slots reserved").foregroundStyle(
          Color.muted)
      }
      ProgressView(value: Double(access.plan.used), total: Double(max(1, access.plan.limit)))
      Text(
        advice.reasons.isEmpty
          ? "These recommendations guide participating agents. macOS does not enforce them."
          : advice.reasons.joined(separator: " · ")
      ).foregroundStyle(Color.muted)
      Stepper(
        "Worker limit   \(access.plan.limit)",
        value: Binding(
          get: { access.plan.limit },
          set: {
            access.plan.limit = $0
            if !model.demo && !model.testing {
              UserDefaults.standard.set($0, forKey: "agentWorkerLimit")
            }
          }), in: max(1, access.plan.used)...256)
      Divider()
      let requests = ([access.pending].compactMap { $0 } + access.waiting).filter {
        $0.request.tool == .reserve
      }
      if !requests.isEmpty {
        SettingsTitle(title: "Waiting for review", icon: "person.2")
        ForEach(requests) { proposal in
          let request = proposal.request
          let client = request.verifiedRunID ?? request.clientID ?? proposal.id.uuidString
          Text("\(client.prefix(8)) · \(request.task ?? "Other") · \(request.workers ?? 0) workers")
        }
        Divider()
      }
      SettingsTitle(title: "Active reservations", icon: "clock")
      if access.plan.claims.isEmpty { Text("No active reservations.").foregroundStyle(Color.muted) }
      ForEach(access.plan.claims) { claim in
        HStack {
          Text(claim.task.capitalized).fontWeight(.medium)
          Text("· \(claim.workers) workers · \(Measure.bytes(claim.memory))").foregroundStyle(
            Color.muted)
          Spacer()
          Text("\(max(0, Int(claim.expires - ProcessInfo.processInfo.systemUptime))) s")
            .monospacedDigit().id(model.clock)
          Button("Release") { _ = access.release(claim.id, owner: claim.owner) }.buttonStyle(
            HWButton())
        }
      }
    }.panel()
  }

  private var history: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        SettingsTitle(title: "Agent history", icon: "clock.arrow.circlepath")
        Spacer()
        Button("Clear activity") { access.clearLog() }.buttonStyle(HWButton())
      }
      if access.log.isEmpty { Text("No recent agent activity.").foregroundStyle(Color.muted) }
      ForEach(access.log) { row in
        Divider()
        HStack(spacing: 14) {
          Text(row.date, style: .time).frame(width: 82, alignment: .leading).monospacedDigit()
            .foregroundStyle(Color.muted)
          Text(
            row.tool.replacingOccurrences(of: "highwater_", with: "").replacingOccurrences(
              of: "_", with: " "
            ).capitalized)
          if let bytes = row.requestedBytes {
            Text(Measure.bytes(bytes)).foregroundStyle(Color.muted)
          }
          if row.count > 1 { Text("×\(row.count)").foregroundStyle(Color.muted) }
          Spacer()
          if let run = row.run { Text(run.prefix(8)).font(.system(.caption, design: .monospaced)) }
          Text(row.status.capitalized).foregroundStyle(Color.current)
        }
      }
    }.panel()
  }
}

private struct TrustEditor: View {
  let model: Monitor
  @State var value: AgentAccess.Grant
  @Environment(\.dismiss) var dismiss
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Label("Trust run \(value.run.prefix(8))", systemImage: "checkmark.shield").font(
        .title2.bold())
      Text(
        "These permissions apply to future requests from the verified helper for this run. Review the pending request separately."
      )
      Toggle("Create run checkpoints", isOn: $value.checkpoints)
      Toggle("Adjust this run’s warning budgets", isOn: $value.budgets)
      Toggle("Manage this run’s reservations", isOn: $value.reservations)
      Toggle("Stop verified child workers without asking", isOn: $value.stop)
      Text(
        "Stopping a worker can interrupt a build and lose unsaved work. File removal and Force Quit always require manual action."
      ).foregroundStyle(Color.muted)
      HStack {
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Button("Allow for this run") {
          if model.agentAccess.mode == .review, model.active, !model.demo, !model.benchmark,
            model.sessions.tracker.isAgentClient(value.id, boundTo: value.run)
          {
            model.agentAccess.grants[value.id] = value
          } else {
            model.message = "This run can no longer be verified."
          }
          dismiss()
        }.buttonStyle(HWButton(primary: true)).disabled(!value.hasActions)
      }
    }.toggleStyle(.switch).padding(25).frame(width: 490)
  }
}

private struct ResponsePreview: View {
  let model: Monitor
  @State var tool = AgentRequest.Tool.health
  @State private var project: String?
  @State private var run: String?
  @State private var reference: String?

  private var selectedProject: String? {
    model.roots.first { $0.id == project }?.id ?? model.roots.first?.id
  }

  private var current: SessionRecord? {
    model.sessions.archive.first { $0.id == run } ?? model.sessions.archive.first
  }

  private var alternatives: [SessionRecord] {
    model.sessions.archive.filter { $0.project == current?.project && $0.id != current?.id }
  }

  private var baseline: String? {
    alternatives.first { $0.id == reference }?.id ?? alternatives.first?.id
  }

  private var request: AgentRequest {
    switch tool {
    case .inspect: AgentRequest(tool: tool, project: selectedProject)
    case .compareRuns: AgentRequest(tool: tool, session: current?.id, baseline: baseline)
    default: AgentRequest(tool: tool)
    }
  }
  @Environment(\.dismiss) var dismiss
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Text("Preview shared data").font(.title2.bold())
        Spacer()
        Picker("Tool", selection: $tool) {
          ForEach(
            AgentRequest.Tool.allCases.filter { $0.isReadOnly && $0 != .requestStatus }, id: \.self
          ) {
            Text($0.rawValue).tag($0)
          }
        }.labelsHidden().frame(width: 232)
      }
      if tool == .inspect, let selectedProject {
        Picker("Project", selection: Binding(get: { selectedProject }, set: { project = $0 })) {
          ForEach(model.roots) { root in Text(model.title(root)).tag(root.id) }
        }
      }
      if tool == .compareRuns, let current {
        Picker("Run", selection: Binding(get: { current.id }, set: { run = $0 })) {
          ForEach(model.sessions.archive) { row in Text(row.id.prefix(8)).tag(row.id) }
        }
        if let baseline {
          Picker("Baseline", selection: Binding(get: { baseline }, set: { reference = $0 })) {
            ForEach(alternatives) { row in Text(row.id.prefix(8)).tag(row.id) }
          }
        }
      }
      let reply =
        request.valid
        ? model.agentAccess.answer(request, current: nil, model: model, preview: true)
        : AgentReply(
          tool == .inspect
            ? "Add a project to preview this response." : "Select two runs in the same project.")
      ScrollView {
        Text(pretty(reply.text)).textSelection(.enabled).font(
          .system(.callout, design: .monospaced)
        )
        .frame(maxWidth: .infinity, alignment: .leading).padding()
      }.background(Color.segment, in: RoundedRectangle(cornerRadius: 12))
      Text(
        "The preview uses current permissions. Only connected clients receive temporary worker or reservation IDs."
      ).foregroundStyle(Color.muted)
      HStack {
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }.padding(24).frame(width: 580, height: 474)
  }
  func pretty(_ value: String) -> String {
    guard let obj = try? JSONSerialization.jsonObject(with: Data(value.utf8)),
      let data = try? JSONSerialization.data(
        withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    else { return value }
    return String(decoding: data, as: UTF8.self)
  }
}
