import DiskKit
import HighwaterCore
import ProcessKit
import RunKit
import SwiftUI

struct ReclaimStop: Identifiable {
  let id = UUID()
  let run: RunSummary
  let workers: [ReclaimWorker]
  let selected: ProcessInstanceID
}

struct ReclaimWorkerSheet: View {
  let model: Monitor
  let review: ReclaimStop
  @Environment(\.dismiss) private var dismiss
  @State private var tickets = [StopTicket]()
  @State private var selected = Set<RunIdentity>()
  @State private var waiting = true
  @State private var results: [RunIdentity: StopResult]?

  private var live: Bool {
    model.active && !model.demo && !model.benchmark
      && model.roots.contains { $0.id == review.run.projectID && !$0.shared }
      && model.sessions.rows.contains { $0.id == review.run.id && $0.state == review.run.state }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(results == nil ? "Stop selected workers?" : "Worker status").font(.title2.bold())
      Text("Only checked workers receive a stop request. Unchecked servers can continue to run.")
      ScrollView {
        VStack(spacing: 0) {
          ForEach(review.workers) { row in
            let key = row.id.runIdentity
            let eligible = tickets.contains { $0.identity == key } && !model.reclaim.kept.contains(row.id)
            HStack(spacing: 10) {
              if results == nil {
                Toggle(row.sample.name, isOn: Binding(get: { selected.contains(key) }, set: {
                  if $0 { selected.insert(key) } else { selected.remove(key) }
                })).toggleStyle(.checkbox).labelsHidden().disabled(waiting || !eligible || !live)
              }
              VStack(alignment: .leading, spacing: 4) {
                Text(row.sample.name + " · PID " + String(key.pid)).fontWeight(.semibold).lineLimit(1)
                Text("Listening ports · " + row.ports).font(.callout).foregroundStyle(Color.muted)
              }
              Spacer()
              if let results {
                switch results[key] {
                case .exited: Text("Exited").foregroundStyle(Color.lagoon)
                case .stillRunning: Text("Still running").foregroundStyle(Color.amber)
                case .unknown: Text("Unknown")
                case .refused: Text("Skipped")
                case nil: Text("Excluded")
                }
              } else {
                if !eligible && !waiting { Text("Excluded").foregroundStyle(Color.muted) }
                Text(Measure.bytes(row.sample.footprintBytes))
              }
            }.padding(.horizontal, 12).frame(height: 56)
            Divider()
          }
        }
      }.frame(height: CGFloat(min(5, review.workers.count)) * 57).panel(0)
      if waiting {
        ProgressView(tickets.isEmpty ? "Verifying workers…" : "Checking for exits…").controlSize(.small)
      } else if results != nil {
        Text("Review any worker that is still running separately before you use Force Quit.")
      } else if !live || tickets.isEmpty {
        Text("Highwater could not verify these workers. No request was sent.").foregroundStyle(Color.amber)
      } else {
        Label("Stopping a worker can interrupt a build. You can lose unsaved work.", systemImage: "exclamationmark.triangle")
        Text("Highwater checks each worker again, sends one stop request and checks the result after five seconds.")
          .font(.callout).foregroundStyle(Color.muted)
      }
      HStack {
        Spacer()
        Button(results == nil ? "Cancel" : "Done", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction).disabled(waiting && !tickets.isEmpty)
        if results == nil {
          Button(selected.count == 1 ? "Stop 1 worker" : "Stop \(selected.count) workers", role: .destructive) {
            submit()
          }.buttonStyle(.borderedProminent).tint(.red).disabled(waiting || selected.isEmpty || !live)
        }
      }
    }.padding(24).frame(width: 510).background(Color.sheet).interactiveDismissDisabled(waiting && !tickets.isEmpty)
      .task {
        let verified = await Task.detached(priority: .userInitiated) { [tracker = model.sessions.tracker, id = review.run.id] in
          tracker.prepareSessionStop(runID: id)
        }.value
        guard !Task.isCancelled else { return }
        tickets = verified.filter { ticket in
          review.workers.contains { $0.id.runIdentity == ticket.identity && $0.worker?.canStop == true
            && $0.worker?.canForceQuit == false && !model.reclaim.kept.contains($0.id) }
        }
        if tickets.contains(where: { $0.identity == review.selected.runIdentity }) {
          selected.insert(review.selected.runIdentity)
        }
        waiting = false
      }
  }

  private func submit() {
    guard !waiting, results == nil, live else { return }
    let targets = tickets.filter { ticket in
      selected.contains(ticket.identity) && !model.reclaim.kept.contains { $0.runIdentity == ticket.identity }
    }
    guard !targets.isEmpty else { return }
    waiting = true
    Task { [sessions = model.sessions] in
      defer { waiting = false }
      guard live, sessions === model.sessions else { tickets = []; return }
      results = await sessions.tracker.stopSession(targets)
      if model.sessions === sessions { await model.workers.sample(model, force: true) }
    }
  }
}

struct ReclaimGroup: Identifiable {
  let category: ReclaimCategory
  let items: [ReclaimLocation]
  var id: String { category.rawValue }
  var total: Int64? { ReclaimScan.total(items) }
  static func groups(_ rows: [ReclaimLocation]) -> [Self] {
    Dictionary(grouping: rows, by: \.category).map { Self(category: $0.key, items: $0.value) }
      .sorted { ($0.total ?? -1) > ($1.total ?? -1) }
  }
}

struct ReclaimFileSheet: View {
  let model: Monitor
  let group: ReclaimGroup
  @Environment(\.dismiss) private var dismiss
  @State private var selected = Set<String>()
  @State private var waiting = false
  @State private var outcomes = [String: String]()
  private var targets: [BuildReview] {
    group.items.filter { selected.contains($0.path) }.compactMap(\.build)
  }
  private var movable: Bool { group.items.contains { $0.build != nil } }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Review " + group.category.rawValue.lowercased()).font(.title2.bold())
      Text(group.category.guidance).fixedSize(horizontal: false, vertical: true)
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(group.items) { item in
            HStack(spacing: 10) {
              if let review = item.build, outcomes.isEmpty {
                Toggle(item.path, isOn: Binding(get: { selected.contains(item.path) }, set: {
                  if $0 { selected.insert(item.path) } else { selected.remove(item.path) }
                })).labelsHidden().toggleStyle(.checkbox)
                  .disabled(waiting || !model.reclaim.canMove(review, model: model))
              }
              VStack(alignment: .leading, spacing: 3) {
                Text((item.path as NSString).lastPathComponent).fontWeight(.medium)
                Text(item.path).font(.callout).foregroundStyle(Color.muted).textSelection(.enabled)
                if let outcome = outcomes[item.path] { Text(outcome).font(.callout).foregroundStyle(Color.activeText) }
                else if let modified = item.modified {
                  Text("Changed " + modified.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(Color.muted)
                }
              }.frame(maxWidth: .infinity, alignment: .leading)
              Text(Measure.bytes(item.bytes)).monospacedDigit()
              Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
              }.buttonStyle(HWButton()).disabled(waiting || outcomes[item.path] != nil)
            }.padding(12)
            Divider()
          }
        }
      }.frame(height: min(CGFloat(group.items.count) * 100, 254)).panel(0)
      if movable && outcomes.isEmpty {
        Text("\(selected.count) selected · \(Measure.bytes(ReclaimScan.total(group.items.filter { selected.contains($0.path) }))) estimated")
          .fontWeight(.semibold)
        Text("Active or unverified folders stay in place. Moving files to the Trash may not increase available space.")
          .font(.callout).foregroundStyle(Color.muted)
      }
      HStack {
        if waiting { ProgressView("Checking folders…").controlSize(.small) }
        Spacer()
        Button(outcomes.isEmpty ? "Cancel" : "Done", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction).disabled(waiting)
        if movable && outcomes.isEmpty {
          Button("Move to Trash", role: .destructive) { submit() }.buttonStyle(.borderedProminent)
            .tint(.red).disabled(waiting || targets.isEmpty || targets.contains { !model.reclaim.canMove($0, model: model) })
        }
      }
    }.padding(24).frame(width: 580).background(Color.sheet).interactiveDismissDisabled(waiting)
  }

  private func submit() {
    guard !waiting, outcomes.isEmpty, !targets.isEmpty else { return }
    waiting = true
    Task { [targets] in
      defer { waiting = false }
      var moved = 0
      for review in targets {
        outcomes[review.path] = "Checking…"
        let result = try? await review.moveToTrash { [model] in
          guard model.reclaim.canMove(review, model: model) else { return false }
          let started = Date()
          await model.workers.sample(model, force: true)
          guard let observed = model.workers.last, observed >= started else { return false }
          return model.reclaim.canMove(review, model: model)
        }
        guard let result else {
          outcomes[review.path] = "Skipped. The folder changed, was busy or could not be verified."
          continue
        }
        moved += 1
        outcomes[review.path] = "Moved to Trash. Available space before " + Measure.bytes(result.before)
          + ", after " + Measure.bytes(result.after) + "."
      }
      model.reclaim.scan = nil
      model.reclaim.notice = "Moved \(moved) of \(targets.count) folders to the Trash. Scan again for current sizes."
    }
  }
}
