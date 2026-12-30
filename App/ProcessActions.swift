import AppKit
import HighwaterCore
import RunKit
import SwiftUI

struct ProcessReview: Identifiable, Sendable {
  let id = UUID()
  let run: RunSummary
  var identity: RunIdentity?
  var action: StopAction = .stop
  var requestID: UUID?
}

struct ProcessActionButton: View {
  let model: Monitor
  let identity: RunIdentity
  @State private var review: ProcessReview?

  init(model: Monitor, identity: RunIdentity) {
    self.model = model
    self.identity = identity
  }

  var body: some View {
    let run = model.sessions.rows.first { $0.workers.contains { $0.identity == identity } }
    let worker = run?.workers.first { $0.identity == identity }
    let force = worker?.canForceQuit == true
    Button(force ? "Force Quit…" : "Stop process…") {
      guard let run else { return }
      review = ProcessReview(run: run, identity: identity, action: force ? .forceQuit : .stop)
    }.buttonStyle(HWButton())
      .disabled(!model.active || model.demo || model.benchmark || worker?.canStop != true)
      .help(
        worker?.canStop != true
          ? "You can stop only verified workers in registered sessions. Use Activity Monitor."
          : force
            ? "The worker is still running. Review Force Quit."
            : "Review this worker before you stop it."
      )
      .sheet(item: $review) { review in ProcessReviewSheet(model: model, review: review) }
  }
}

struct ProcessReviewSheet: View {
  let model: Monitor
  let review: ProcessReview
  @Environment(\.dismiss) private var dismiss
  @State private var tickets: [StopTicket]?
  @State private var selected = Set<RunIdentity>()
  @State private var waiting = false
  @State private var results: [RunIdentity: StopResult]?

  private var session: Bool { review.identity == nil }
  private var force: Bool { review.action == .forceQuit }
  private var project: Root? {
    model.roots.first { $0.id == review.run.projectID && !$0.shared }
  }
  private var live: Bool {
    if let id = review.requestID, model.agentAccess.receipts[id]?.status != "reviewOpened" {
      return false
    }
    return model.active && !model.demo && !model.benchmark && project != nil
      && model.sessions.rows.contains { $0.id == review.run.id && $0.state == review.run.state }
  }
  private var title: String {
    if results != nil { return "Process status" }
    if force { return "Force quit this process?" }
    if !session { return "Stop this process?" }
    return review.run.state == .ended ? "Stop remaining workers?" : "Review session workers"
  }
  private var confirm: String {
    if force { return "Force Quit" }
    if !session { return "Stop process" }
    return selected.count == 1 ? "Stop 1 worker" : "Stop \(selected.count) workers"
  }
  private var impact: String {
    if force {
      return
        "The worker is still running after a stop request. Force Quit ends it immediately. You can lose unsaved work."
    }
    let risk =
      selected.contains(review.run.root)
      ? "Stopping the main process can end the session and interrupt other workers."
      : "Stopping a worker can interrupt other tasks."
    return
      "\(risk) You can lose unsaved work. Highwater sends one stop request to each selected process and checks again after five seconds."
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 15) {
      HStack(spacing: 12) {
        Image(systemName: force ? "exclamationmark.triangle.fill" : "terminal")
          .font(.title2).foregroundStyle(force ? Color.danger : Color.current)
        VStack(alignment: .leading, spacing: 3) {
          Text(title).font(.title2.bold())
          Text(project.map(model.title) ?? "Project unavailable").foregroundStyle(Color.muted)
            .lineLimit(1).truncationMode(.middle)
        }
      }
      if let tickets {
        if tickets.isEmpty || (!live && !waiting && results == nil) {
          Text("Highwater cannot verify this selection. No stop request was sent.")
          activityMonitor
        } else {
          if session && results == nil {
            VStack(alignment: .leading, spacing: 5) {
              Text("Clear the checkbox for each worker you want to keep running.")
              HStack {
                Text("\(selected.count) of \(tickets.count) selected")
                if let bytes = selectedMemory(tickets) {
                  Text("· \(Measure.bytes(bytes)) in use")
                }
                Spacer()
                if tickets.count < review.run.workers.count {
                  Text("\(review.run.workers.count - tickets.count) ineligible")
                }
              }.font(.callout).foregroundStyle(Color.muted).monospacedDigit()
            }
          }
          ScrollView {
            LazyVStack(spacing: 0) {
              ForEach(tickets, id: \.identity) { ticket in
                if ticket.identity != tickets.first?.identity { Divider() }
                row(ticket)
              }
            }
          }.frame(height: CGFloat(min(4, tickets.count)) * 59).panel(0)
          if waiting {
            HStack {
              ProgressView().controlSize(.small)
              Text("Checking which processes exited…")
            }
          } else if let results {
            if results.values.contains(.refused) {
              Text("Highwater did not send a signal to skipped workers.")
            }
            if results.values.contains(.stillRunning) && !force {
              Text("Review each worker that is still running before you use Force Quit.")
            }
            if results.values.contains(.unknown) || results.values.contains(.refused)
              || (force && results.values.contains(.stillRunning))
            {
              activityMonitor
            }
          } else {
            Text(impact).fixedSize(horizontal: false, vertical: true)
            Text("Highwater checks each worker again and skips any that changed.")
              .font(.callout).foregroundStyle(Color.muted)
          }
        }
      } else {
        ProgressView("Checking workers…").controlSize(.small)
      }
      HStack {
        Spacer()
        Button(results == nil ? "Cancel" : "Done", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction).disabled(waiting)
        if let tickets, !tickets.isEmpty, live, results == nil {
          Button(confirm, role: .destructive) { submit(tickets) }
            .buttonStyle(.borderedProminent).tint(.red).disabled(waiting || selected.isEmpty)
        }
      }.buttonStyle(.bordered)
    }.padding(24).frame(width: 500, alignment: .leading).background(Color.sheet)
      .interactiveDismissDisabled(waiting)
      .onDisappear {
        if let id = review.requestID, !waiting, results == nil,
          model.agentAccess.receipts[id]?.status == "reviewOpened"
        {
          model.agentAccess.complete(id, tickets?.isEmpty == true ? "refused" : "cancelled")
        }
      }
      .task { await prepare() }
  }

  private var activityMonitor: some View {
    Button("Open Activity Monitor ↗") {
      NSWorkspace.shared.open(
        URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
    }.buttonStyle(.link).disabled(model.demo)
  }

  private func row(_ ticket: StopTicket) -> some View {
    let key = ticket.identity
    let start = Date(timeIntervalSince1970: Double(key.startSeconds))
    return HStack(spacing: 10) {
      if session && results == nil {
        Toggle(
          ticket.name,
          isOn: Binding(
            get: { selected.contains(key) },
            set: { if $0 { selected.insert(key) } else { selected.remove(key) } }
          )
        ).toggleStyle(.checkbox).labelsHidden().disabled(waiting)
      }
      VStack(alignment: .leading, spacing: 3) {
        Text(ticket.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle).help(
          ticket.name)
        Text(
          "PID \(String(key.pid)) · \(Measure.age(start)) old\(ticket.isRoot ? " · Main process" : "")"
        )
        .font(.callout).foregroundStyle(Color.muted)
      }
      Spacer()
      if let results {
        switch results[key] {
        case .exited: Text("Exited").foregroundStyle(Color.lagoon)
        case .stillRunning: Text("Still running").foregroundStyle(Color.amber)
        case .unknown: Text("Unknown").foregroundStyle(Color.amber)
        case .refused: Text("Skipped")
        case nil: Text("Excluded").foregroundStyle(Color.muted)
        }
      } else {
        Text(Measure.bytes(ticket.footprintBytes)).monospacedDigit()
      }
    }.padding(.horizontal, 12).frame(height: 58)
  }

  private func selectedMemory(_ tickets: [StopTicket]) -> Int64? {
    var total: Int64 = 0
    for ticket in tickets where selected.contains(ticket.identity) {
      guard let bytes = ticket.footprintBytes, total <= Int64.max - bytes else { return nil }
      total += bytes
    }
    return total
  }

  private func prepare() async {
    guard tickets == nil else { return }
    guard live else {
      tickets = []
      return
    }
    let verified = await Task.detached(priority: .userInitiated) {
      [tracker = model.sessions.tracker, review] in
      if let identity = review.identity {
        guard let ticket = tracker.prepareStop(identity, action: review.action),
          ticket.runID == review.run.id
        else { return [StopTicket]() }
        return [ticket]
      }
      let candidates = Set(review.run.workers.filter(\.canStop).map(\.identity))
      return tracker.prepareSessionStop(runID: review.run.id).filter {
        candidates.contains($0.identity)
      }
    }.value
    guard !Task.isCancelled else { return }
    selected = Set(verified.map(\.identity))
    tickets = verified
  }

  private func submit(_ tickets: [StopTicket]) {
    let targets = tickets.filter { selected.contains($0.identity) }
    guard live, !waiting, results == nil, !targets.isEmpty else { return }
    waiting = true
    Task { [sessions = model.sessions] in
      defer { waiting = false }
      guard model.sessions === sessions, live else {
        self.tickets = []
        return
      }
      if session {
        results = await sessions.tracker.stopSession(targets)
      } else if let ticket = targets.first {
        let result = await sessions.tracker.stop(ticket)
        results = [ticket.identity: result]
        if let id = review.requestID { model.agentAccess.complete(id, result.rawValue) }
        // Sampling can remove the presenting row before verification completes.
        guard model.active, model.sessions === sessions, !model.demo else { return }
        let name = "\(ticket.name) · PID \(String(ticket.identity.pid))"
        switch result {
        case .exited: model.message = "\(name) exited."
        case .stillRunning: model.message = "\(name) is still running."
        case .unknown: model.message = "Check \(name) in Activity Monitor. Its status is unknown."
        case .refused: model.message = "Highwater skipped \(name). No stop request was sent."
        }
      }
      guard model.active, model.sessions === sessions, !model.demo else { return }
      Task { await model.workers.sample(model, force: true) }
    }
  }
}
