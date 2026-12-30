import HighwaterCore
import ProcessKit
import SwiftUI

struct QuickQuery {
  let text: String
  let port: UInt16?
  let portsOnly: Bool
  let terms: [String]
  let pid: Int32?
  var needsListeners: Bool { portsOnly || port != nil }

  init(_ input: String) {
    text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let words = text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    pid = Int32(text) ?? (words.count == 2 && words.first == "pid" ? Int32(words[1]) : nil)
    let portIndex = words.firstIndex { $0 == "port" || $0 == "ports" }
    portsOnly = text.hasPrefix(":") || portIndex != nil || text.hasPrefix("localhost:")
    let number = portIndex.map { words.dropFirst($0 + 1).first } ?? words.last
    port = portsOnly || words.count == 1 ? number.flatMap { UInt16($0) } : nil
    terms = words.filter {
      !["what", "s", "using", "show", "me", "the", "a", "is", "my", "on", "for"].contains($0)
    }
  }

  func matches(_ value: String) -> Bool {
    guard !text.isEmpty else { return true }
    guard !terms.isEmpty else { return value.localizedCaseInsensitiveContains(text) }
    return terms.allSatisfy { value.localizedCaseInsensitiveContains($0) }
  }
}

struct QuickResult: Identifiable {
  enum Destination {
    case page(Page)
    case app(String)
    case process(ProcessTarget)
    case project(Root)
    case mark(Root?)
    case agent(AgentKey)
    case run(String)
    case incident(String)
    case listeners
  }
  let id: String
  let title: String
  let detail: String
  let icon: String
  let destination: Destination
  var listening = false
  var stop: ManualStopTarget?

  @MainActor func open(_ model: Monitor) {
    switch destination {
    case .page(let page): model.open(page)
    case .app(let id):
      model.workers.appSelection = id
      model.open(.apps)
    case .process(let target): model.workers.inspected = target
    case .project(let root): model.open(.projects, root: root)
    case .mark(let root):
      model.range = .mark
      model.open(root == nil ? .overview : .projects, root: root)
    case .agent(let key): model.showAgent(key)
    case .run(let id):
      model.sessions.selected = id
      model.open(.sessions)
    case .incident(let id): model.showIncident(id)
    case .listeners: break
    }
  }

  @MainActor static func results(
    _ query: QuickQuery, model: Monitor,
    ports: [ProcessInstanceID: [UInt16]] = [:]
  ) -> [Self] {
    let rows = query.text.isEmpty ? [] : model.workers.processRows(demo: model.demo)
    var hits = [Self]()
    func project(_ id: String?) -> String? {
      model.roots.first { $0.id == id }.map(model.title)
    }
    if query.needsListeners {
      for row in rows {
        let numbers = ports[row.id] ?? row.worker?.listeningPorts ?? []
        guard !numbers.isEmpty else { continue }
        if let port = query.port {
          guard numbers.contains(port) else { continue }
        } else if query.text != ":"
          && !query.matches("all listening ports port servers \(row.name)")
        {
          continue
        }
        let matched = query.port.map { [$0] } ?? numbers
        let target = row.target(matching: matched)
        let label = matched.map { ":\($0)" }.joined(separator: " ")
        let info = [project(row.project), row.member?.agent, row.member?.host, "PID \(row.id.pid)"]
          .compactMap { $0 }.joined(separator: " · ")
        hits.append(
          Self(
            id: "port-" + row.id.key, title: row.name + " · " + label,
            detail: info, icon: "network", destination: .process(target), listening: true,
            stop: row.worker.flatMap { ManualStopTarget($0, ports: matched, model: model) }))
        if query.port != nil {
          if let root = row.member?.agentRoot,
            let agent = model.workers.agents.live.first(where: { $0.session.id == root })
          {
            hits.append(
              Self(
                id: "parent-" + row.id.key, title: "Inspect the parent session",
                detail: agent.session.name + " · PID " + agent.pid, icon: "terminal",
                destination: .agent(agent.id)))
          }
          if let worker = row.worker {
            let date = Date(timeIntervalSince1970: Double(worker.id.startSeconds))
            hits.append(
              Self(
                id: "start-" + row.id.key, title: "Show when this server started",
                detail: date.formatted(), icon: "clock", destination: .process(target)))
          }
        }
      }
    }
    if query.text.isEmpty || (query.port != nil && !hits.isEmpty)
      || (!query.portsOnly && query.matches("all listening ports servers"))
    {
      hits.append(
        Self(
          id: "listeners", title: "Show all listening ports", detail: "Local processes",
          icon: "network", destination: .listeners))
    }
    if query.portsOnly { return hits }
    if !query.text.isEmpty {
      for row in rows {
        if let pid = query.pid {
          guard pid == row.id.pid else { continue }
        } else if !query.matches("process PID \(row.id.pid) \(row.name)") {
          continue
        }
        let knownPorts = row.worker?.listeningPorts ?? []
        hits.append(
          Self(
            id: "pid-" + row.id.key, title: row.name,
            detail: "PID \(row.id.pid) · "
              + (knownPorts.isEmpty ? "" : servicePorts(knownPorts) + " · ")
              + (project(row.project) ?? row.member?.host ?? "Process"),
            icon: "terminal", destination: .process(row.target),
            stop: row.worker.flatMap { ManualStopTarget($0, model: model) }))
      }
    }

    if query.matches("remaining workers left over leftover workers still running reclaim cleanup") {
      hits.append(
        Self(
          id: "workers", title: "Remaining workers", detail: "Review in Reclaim",
          icon: "square.stack.3d.up", destination: .page(.reclaim)))
    }
    if let mark = model.safety.mark, query.matches("changes since last mark") {
      hits.append(
        Self(
          id: "mark", title: "Changes since mark", detail: mark.at.formatted(),
          icon: "flag", destination: .mark(nil)))
    }
    for root in model.roots {
      let name = model.title(root)
      if !query.text.isEmpty && query.matches("project folder " + name) {
        hits.append(
          Self(
            id: "root-" + root.id, title: name, detail: "Workspaces · Project",
            icon: "folder", destination: .project(root)))
      }
      if !query.text.isEmpty, model.safety.mark?.projects[root.id] != nil,
        query.matches(name + " changes since last mark")
      {
        hits.append(
          Self(
            id: "mark-" + root.id, title: name + " · Changes since mark",
            detail: "Workspaces", icon: "flag", destination: .mark(root)))
      }
    }
    if !query.text.isEmpty {
      for app in model.workers.applications.apps where query.matches("application " + app.name) {
        hits.append(
          Self(
            id: "app-" + app.id, title: app.name,
            detail: "Application · " + appBytes(app.total.bytes),
            icon: "macwindow", destination: .app(app.id)))
      }
      for agent in model.workers.agents.live
      where query.matches("agent session " + agent.session.name) {
        hits.append(
          Self(
            id: "agent-" + agent.id.instance.key, title: agent.session.name,
            detail: "Agent session · PID " + agent.pid, icon: "terminal",
            destination: .agent(agent.id)))
      }
      let survivors = Dictionary(
        uniqueKeysWithValues: model.sessions.rows.map { ($0.id, $0.survivors.count) })
      for record in model.sessions.archive {
        let workers = survivors[record.id] ?? 0
        let name = project(record.project) ?? "Tracked run"
        let subject = workers > 0 ? "remaining workers still running" : "tracked run"
        guard query.matches(record.label + " " + name + " " + subject) else { continue }
        hits.append(
          Self(
            id: "run-" + record.id, title: record.label + " · " + name,
            detail: workers > 0 ? "\(workers) remaining workers" : record.start.formatted(),
            icon: "terminal", destination: .run(record.id)))
        if hits.count >= 30 { break }
      }
    }
    for item in model.safety.records {
      let title = AlertCard(model: model, item: item).title
      let status = item.resolvedAt == nil ? "Incident" : "Recovered"
      let owner = project(item.projectID)
      guard
        query.matches(
          "recent incidents timeline alerts \(item.family) \(title) \(status) \(owner ?? "")")
      else { continue }
      let detail = [owner, status, item.firstSeen.formatted()].compactMap { $0 }.joined(
        separator: " · ")
      hits.append(
        Self(
          id: "incident-" + item.id, title: title, detail: detail,
          icon: "clock.arrow.circlepath", destination: .incident(item.id)))
      if hits.count >= (query.text.isEmpty ? 7 : 40) { break }
    }
    for page in Page.allCases where query.matches(page.rawValue + " " + page.heading) {
      hits.append(
        Self(
          id: "page-" + page.rawValue, title: page == .incidents ? page.heading : page.rawValue,
          detail: page.heading,
          icon: page.icon, destination: .page(page)))
    }
    return hits
  }
}

struct QuickSearch: View {
  let model: Monitor
  @State private var query = ""
  @State private var selection = 0
  @State private var ports: [ProcessInstanceID: [UInt16]] = [:]
  @State private var checking = false
  @State private var stop: ManualStopTarget?

  private func choose(_ result: QuickResult) {
    if case .listeners = result.destination {
      query = ":"
      return
    }
    model.quick.afterDismiss = { [weak model] in
      if let model { result.open(model) }
    }
    model.quick.sheet = nil
  }

  var body: some View {
    let request = QuickQuery(query)
    let results = QuickResult.results(request, model: model, ports: ports)
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Image(systemName: "magnifyingglass").foregroundStyle(Color.muted)
        QuickField(query: $query) { command in
          switch command {
          case .up: selection = max(0, selection - 1)
          case .down: selection = max(0, min(results.count - 1, selection + 1))
          case .open: if results.indices.contains(selection) { choose(results[selection]) }
          case .cancel: model.quick.sheet = nil
          }
        }.onChange(of: query) { selection = 0 }
        Button("esc") { model.quick.sheet = nil }.keyboardShortcut(.cancelAction)
          .font(.callout).accessibilityLabel("Close search")
      }.font(.system(size: 18)).padding(19)
      Divider()
      if results.isEmpty {
        ContentUnavailableView(
          checking ? "Checking listening ports…" : "No matches",
          systemImage: "magnifyingglass"
        ).frame(height: 180)
      } else {
        ScrollViewReader { reader in
          ScrollView {
            LazyVStack(spacing: 1) {
              ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                HStack(spacing: 0) {
                  Button {
                    choose(result)
                  } label: {
                    HStack(spacing: 14) {
                      Image(systemName: result.icon).font(.title2).foregroundStyle(Color.current)
                        .frame(width: 24)
                      VStack(alignment: .leading, spacing: 4) {
                        Text(result.title).font(.headline)
                        Text(result.detail).font(.callout).foregroundStyle(Color.muted)
                      }.lineLimit(1).truncationMode(.middle)
                      Spacer()
                      if result.listening {
                        Label("Listening", systemImage: "circle.fill").foregroundStyle(
                          Color.activeText
                        ).font(.callout)
                      }
                      Image(systemName: "return").foregroundStyle(Color.muted)
                    }.padding(.horizontal, 13).frame(height: 61).contentShape(Rectangle())
                  }.buttonStyle(InspectRowStyle())
                  if let target = result.stop {
                    Button {
                      stop = target
                    } label: {
                      Text("Stop…").foregroundStyle(Color.danger)
                    }
                    .buttonStyle(HWButton()).padding(.trailing, 10)
                    .accessibilityLabel(
                      "Review stop for " + target.identity.name + ", PID " + String(target.id.pid)
                    )
                  }
                }.id(index)
                  .background(
                    index == selection ? Color.selectedRow : .clear,
                    in: RoundedRectangle(cornerRadius: 9)
                  )
                  .accessibilityAddTraits(index == selection ? .isSelected : [])
              }
            }.padding(10)
          }.frame(height: CGFloat(min(results.count, 5)) * 62 + 20)
            .onChange(of: selection) { reader.scrollTo(selection) }
            .onChange(of: query) { reader.scrollTo(0) }
        }
      }
      Divider()
      HStack {
        Label(checking ? "Checking ports…" : "Local search", systemImage: "lock")
        Spacer()
        Text("↑ ↓  Navigate     ↵  Open")
      }.font(.callout).foregroundStyle(Color.muted).padding(16)
    }.frame(width: 620)
      .onChange(of: results.count) { selection = min(selection, max(0, results.count - 1)) }
      .sheet(item: $stop) { ManualStopSheet(model: model, target: $0) }
      .task {
        if !model.demo && Date().timeIntervalSince(model.workers.last ?? .distantPast) > 2 {
          await model.workers.sample(model, force: true)
        }
      }
      .task(id: request.needsListeners ? model.workers.last ?? .distantPast : nil) {
        guard request.needsListeners else {
          checking = false
          ports = [:]
          return
        }
        if model.demo {
          ports = Dictionary(
            uniqueKeysWithValues: model.workers.processRows(demo: true)
              .filter { $0.name == "node" }.map { ($0.id, [UInt16(3000)]) })
          return
        }
        checking = true
        let identities = model.workers.live.filter { $0.projectID == nil }.map(\.identity)
        let values = await model.workers.collector.listeners(identities)
        guard !Task.isCancelled else { return }
        ports = values
        checking = false
      }
  }
}

// Let the field editor handle text input and IME composition. Route its navigation commands
// to the result list without moving keyboard focus out of the field.
private struct QuickField: NSViewRepresentable {
  enum Command { case up, down, open, cancel }
  @Binding var query: String
  let perform: (Command) -> Void

  final class Coordinator: NSObject, NSTextFieldDelegate {
    var field: QuickField
    init(_ field: QuickField) { self.field = field }

    func controlTextDidChange(_ notification: Notification) {
      if let input = notification.object as? NSTextField { field.query = input.stringValue }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool
    {
      switch selector {
      case #selector(NSResponder.moveUp(_:)): field.perform(.up)
      case #selector(NSResponder.moveDown(_:)): field.perform(.down)
      case #selector(NSResponder.insertNewline(_:)): field.perform(.open)
      case #selector(NSResponder.cancelOperation(_:)): field.perform(.cancel)
      default: return false
      }
      return true
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator(self) }
  func makeNSView(context: Context) -> NSTextField {
    let input = NSTextField()
    input.delegate = context.coordinator
    input.isBordered = false
    input.drawsBackground = false
    input.focusRingType = .none
    input.font = .systemFont(ofSize: 18)
    input.placeholderString = "Search :3000, process name, PID, project or incident"
    input.setAccessibilityLabel("Quick search")
    input.cell?.isScrollable = true
    input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    DispatchQueue.main.async { input.window?.makeFirstResponder(input) }
    return input
  }
  func updateNSView(_ input: NSTextField, context: Context) {
    context.coordinator.field = self
    if input.stringValue != query {
      input.stringValue = query
      input.window?.makeFirstResponder(input)
    }
  }
}
