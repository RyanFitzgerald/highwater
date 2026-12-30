import ProcessKit
import RunKit
import SwiftUI

/// Only a user selection in the live app can start this review.
struct ManualStopTarget: Identifiable, Sendable {
  let identity: ProcessIdentity
  let requiredPorts: [UInt16]
  let runID: String?
  let generation: Int
  var id: ProcessInstanceID { identity.id }

  @MainActor init?(_ worker: ProcessSample, ports: [UInt16] = [], model: Monitor) {
    let key = worker.id
    guard model.active, !model.demo, !model.benchmark, !model.reclaim.kept.contains(key),
      key.sessionID == model.workers.collector.sessionID, key.pid > 1, key.pid != getpid(),
      worker.realUID == getuid(), worker.effectiveUID == getuid(), !worker.isSharedLauncher,
      let image = worker.executableID, UUID(uuidString: image) != nil
    else { return nil }
    let runs = model.sessions.rows.filter { run in
      run.workers.contains { $0.identity == key.runIdentity }
    }
    guard runs.count <= 1 else { return nil }
    if let run = runs.first {
      guard run.workers.contains(where: { $0.identity == key.runIdentity && $0.canStop }),
        model.roots.contains(where: { $0.id == run.projectID && !$0.shared })
      else { return nil }
    } else if worker.runID != nil {
      return nil
    }
    runID = runs.first?.id
    identity = worker.identity
    requiredPorts = ports
    generation = model.gap
  }

  @MainActor func current(in model: Monitor) -> Bool {
    guard generation == model.gap, let sample = model.workers.live.first(where: { $0.id == id }),
      let latest = ManualStopTarget(sample, model: model)
    else { return false }
    return latest.runID == runID && sample.executableID == identity.executableID
      && sample.parentPID == identity.parentPID && sample.name == identity.name
  }

  func ports(in collector: ProcessMonitor) async -> [UInt16]? {
    let live = await collector.listeners([identity])[id] ?? []
    return requiredPorts.allSatisfy(live.contains) ? live : nil
  }

  @MainActor func prepare(in model: Monitor) async -> LocalStopReview? {
    guard current(in: model), let observed = await ports(in: model.workers.collector),
      let image = identity.executableID
    else { return nil }
    let tracker = model.sessions.tracker
    let review = await Task.detached(priority: .userInitiated) { [self] () -> LocalStopReview? in
      if let runID {
        guard let ticket = tracker.prepareStop(id.runIdentity), ticket.runID == runID else {
          return nil
        }
        return LocalStopReview(target: self, ports: observed, route: .tracked(tracker, ticket))
      }
      guard
        let request = ManualProcessStop(
          id.runIdentity, parentPID: identity.parentPID, executableID: image)
      else { return nil }
      return LocalStopReview(target: self, ports: observed, route: .local(request))
    }.value
    return current(in: model) && !Task.isCancelled ? review : nil
  }
}

struct LocalStopReview: Sendable {
  enum Route: Sendable {
    case local(ManualProcessStop)
    case tracked(RunMonitor, StopTicket)
  }
  let target: ManualStopTarget
  let ports: [UInt16]
  let route: Route

  @MainActor func submit(_ action: StopAction, in model: Monitor) async -> StopResult {
    guard await target.ports(in: model.workers.collector) != nil, !Task.isCancelled,
      target.current(in: model)
    else { return .refused }
    switch route {
    case .local(let request):
      return await request.submit(action)
    case .tracked(let tracker, let ticket):
      guard tracker === model.sessions.tracker else { return .refused }
      if action == .stop { return await tracker.stop(ticket) }
      guard let force = tracker.prepareStop(ticket.identity, action: .forceQuit),
        force.runID == ticket.runID
      else { return .refused }
      return await tracker.stop(force)
    }
  }
}

struct ManualStopSheet: View {
  let model: Monitor
  let target: ManualStopTarget
  @Environment(\.dismiss) private var dismiss
  @State private var review: LocalStopReview?
  @State private var folder: String?
  @State private var action = StopAction.stop
  @State private var waiting = false
  @State private var result: StopResult?
  private var force: Bool { action == .forceQuit }

  var body: some View {
    let process = target.identity
    let started = Date(timeIntervalSince1970: Double(target.id.startSeconds))
    let ports = review?.ports ?? target.requiredPorts
    VStack(alignment: .leading, spacing: 16) {
      Label(
        result != nil
          ? "Process status" : force ? "Force quit this process?" : "Stop this process?",
        systemImage: force ? "exclamationmark.triangle" : "terminal"
      )
      .font(.title2.bold())
      VStack(spacing: 9) {
        HStack {
          Text(process.name).font(.headline).lineLimit(1).truncationMode(.middle)
          Spacer()
          Text("PID " + String(target.id.pid)).foregroundStyle(Color.muted)
        }
        Divider()
        if !target.requiredPorts.isEmpty {
          LabeledContent("Selected ports", value: servicePorts(target.requiredPorts))
            .foregroundStyle(Color.activeText)
        }
        let others = ports.filter { !target.requiredPorts.contains($0) }
        if !others.isEmpty {
          LabeledContent(
            target.requiredPorts.isEmpty ? "TCP ports" : "Other ports",
            value: servicePorts(others)
          ).lineLimit(3)
        }
        LabeledContent("Started", value: started.formatted(date: .abbreviated, time: .standard))
        if let folder {
          LabeledContent("Working folder", value: folder).lineLimit(1).truncationMode(.middle)
        }
        LabeledContent("Parent", value: parentLabel)
      }.labeledContentStyle(DetailRowStyle()).monospacedDigit().textSelection(.enabled).panel()
      Group {
        if waiting {
          HStack {
            ProgressView().controlSize(.small)
            Text("Checking for exit after five seconds…")
          }
        } else if let result {
          switch result {
          case .exited:
            Label("The process exited.", systemImage: "checkmark.circle").foregroundStyle(
              Color.hwGreen)
            if !ports.isEmpty {
              Text("Another process can still use the port. Check the search results again.")
            }
          case .refused:
            Text(
              "Highwater could not verify or stop this process. It may be protected or the selection may have changed. Check it in Activity Monitor."
            )
          case .unknown:
            Text(
              "Highwater sent the request but could not verify the result. Check Activity Monitor.")
          case .stillRunning:
            Text("The process is still running after five seconds.")
          }
        } else if review == nil {
          ProgressView("Checking process and ports…").controlSize(.small)
        } else if force {
          Text("Force Quit ends the process immediately. You can lose unsaved work.")
        } else {
          Text(
            "Highwater asks this process to exit. This can interrupt other tasks and cause loss of unsaved work."
          )
          if !ports.isEmpty {
            Text("This affects all ports for this process. A parent app may restart it.")
              .foregroundStyle(Color.muted)
          }
        }
      }.fixedSize(horizontal: false, vertical: true)
      HStack {
        if result == .refused || result == .unknown || (result == .stillRunning && force) {
          Button("Activity Monitor ↗") {
            NSWorkspace.shared.open(
              URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
          }.buttonStyle(.link)
        }
        Spacer()
        Button(result == nil ? "Cancel" : "Done", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction).buttonStyle(.bordered).disabled(waiting)
        if result == .stillRunning && !force {
          Button("Review Force Quit…") {
            action = .forceQuit
            result = nil
          }
        } else if let review, result == nil {
          Button(force ? "Force Quit" : "Stop process", role: .destructive) { submit(review) }
            .buttonStyle(.borderedProminent).tint(.red).disabled(waiting)
        }
      }
    }.padding(22).frame(width: 460, alignment: .leading).background(Color.sheet)
      .interactiveDismissDisabled(waiting)
      .task {
        guard review == nil, result == nil else { return }
        folder = await model.workers.collector.folderLabels([target.identity])[target.id]
        review = await target.prepare(in: model)
        if review == nil { result = .refused }
      }
  }

  private var parentLabel: String {
    let pid = target.identity.parentPID
    let parent = model.workers.live.first {
      $0.id.pid == pid
        && ($0.id.startSeconds, $0.id.startMicroseconds)
          <= (target.id.startSeconds, target.id.startMicroseconds)
    }
    return (parent.map { $0.name + " · " } ?? "") + "PID " + String(pid)
  }

  private func submit(_ review: LocalStopReview) {
    guard !waiting, result == nil else { return }
    waiting = true
    Task {
      result = await review.submit(action, in: model)
      waiting = false
      if model.active && !model.demo {
        await model.workers.sample(model, force: true)
        if model.active { model.detection.tick(model) }
      }
    }
  }
}
