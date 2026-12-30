import HighwaterCore
import ProcessKit
import SwiftUI

private func diskSize(_ bytes: Int64?) -> String {
  if let bytes, (1_073_741_824..<10_737_418_240).contains(bytes) {
    return String(format: "%.2f GiB", Double(bytes) / 1_073_741_824)
  }
  return Measure.bytes(bytes)
}

extension ProjectState {
  var diskReading: Int64? { available ? total : scannedBytes ?? total }
  var diskLabel: String {
    guard let value = diskReading else { return "—" }
    return (available ? "" : scannedBytes == nil ? "Last " : "≥ ") + diskSize(value)
  }
  var diskHelp: String {
    guard let value = diskReading else { return reason ?? "Waiting for a disk reading" }
    let label =
      available ? "Allocated" : scannedBytes == nil ? "Last complete scan" : "Measured so far"
    return "\(label) · \(value.formatted()) bytes"
  }
  var indexSummary: String {
    if !available { return storageStatus ?? health }
    var parts = [health]
    if diagnostics?.indexedFiles != nil || files > 0 { parts.append("\(files.formatted()) files") }
    if directories > 0 { parts.append("\(directories.formatted()) folders") }
    return parts.joined(separator: " · ")
  }
}

extension Monitor {
  func sortedProjects(_ order: TableOrder, query: String = "") -> [Root] {
    let matches = roots.filter {
      query.isEmpty || title($0).localizedCaseInsensitiveContains(query)
    }
    switch order.column {
    case .name: return order.sorted(matches) { title($0).lowercased() }
    case .workers: return order.sorted(matches) { states[$0.id]?.workers }
    case .cpu: return order.sorted(matches) { states[$0.id]?.cpu }
    case .memory: return order.sorted(matches) { states[$0.id]?.currentMemory }
    case .disk: return order.sorted(matches) { states[$0.id]?.diskReading }
    default: return order.sorted(matches, by: delta)
    }
  }
}

struct ProjectTable: View {
  let model: Monitor
  let query: String
  @Binding var order: TableOrder
  var body: some View {
    let matches = model.sortedProjects(order, query: query)
    let overview = model.page == .overview
    VStack(spacing: 0) {
      HStack(spacing: 8) {
        SortHeader("Project", .name, $order)
        SortHeader("Workers", .workers, $order, 64)
        SortHeader("Memory", .memory, $order, 77)
        SortHeader("CPU", .cpu, $order, 51)
        SortHeader("Disk used", .disk, $order, 85)
        SortHeader("Disk change", .change, $order, 96)
        Color.clear.frame(width: 12)
      }.font(.system(size: 11.5, weight: .semibold)).frame(height: 34)
        .padding(.horizontal, 14).background(Color.tableHeading)
      if matches.isEmpty {
        Text("No matching projects").foregroundStyle(Color.muted).frame(
          maxWidth: .infinity, minHeight: 86)
      }
      ForEach(matches.prefix(overview ? (model.safety.top == nil ? 5 : 4) : Int.max)) { root in
        Divider()
        row(root, state: model.states[root.id] ?? ProjectState())
      }
    }.panel(0)
    if !overview {
      Text(
        "Disk used estimates allocated space. Disk change covers "
          + (model.range == .mark
            ? "the time since the mark." : "the last " + model.range.rawValue + ".")
      )
      .font(.callout).foregroundStyle(Color.muted)
    }
  }

  private func row(_ root: Root, state: ProjectState) -> some View {
    Button {
      model.open(.projects, root: root)
    } label: {
      HStack(spacing: 8) {
        VStack(alignment: .leading, spacing: 2) {
          FolderName(model: model, root: root)
          if !state.available {
            let scanning = state.health == "Warming"
            Text(
              scanning ? "Scanning · " + state.directories.formatted() + " folders" : state.health
            )
            .font(.caption).foregroundStyle(Color.muted).help(state.reason ?? state.indexSummary)
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
        Text(state.workers.map(String.init) ?? "—").frame(width: 64, alignment: .trailing)
        Text(Measure.bytes(state.currentMemory)).frame(width: 77, alignment: .trailing)
        Text(percent(state.cpu)).frame(width: 51, alignment: .trailing)
        Text(state.diskLabel).foregroundStyle(state.available ? Color.ink : Color.muted)
          .frame(width: 85, alignment: .trailing).help(state.diskHelp)
        Text(Measure.bytes(model.delta(root), signed: true)).foregroundStyle(model.deltaColor(root))
          .frame(width: 96, alignment: .trailing)
        Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
          .foregroundStyle(Color.muted).frame(width: 12)
      }.monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
        .frame(height: state.available ? (model.safety.top == nil ? 38 : 34) : 49)
        .padding(.horizontal, 14).contentShape(Rectangle())
    }.buttonStyle(InspectRowStyle())
  }
}

struct ProjectDisk: View {
  let model: Monitor
  let root: Root
  let state: ProjectState
  var showPorts: (() -> Void)? = nil

  var body: some View {
    let sessions = model.workers.agents.live.filter { $0.projects.contains(root.id) }
    LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 12)], spacing: 12) {
      Stat(name: "Project size", symbol: "folder", value: state.diskLabel, detail: state.health)
        .help(state.diskHelp).panel()
      Stat(
        name: "Disk change", symbol: "internaldrive",
        value: Measure.bytes(model.delta(root), signed: true), detail: model.range.rawValue,
        color: .lagoon
      ).panel()
      Stat(
        name: "Active sessions", symbol: "terminal",
        value: model.workers.snapshot == nil && !model.demo ? "—" : String(sessions.count),
        detail: "Linked agents", color: .violet
      ).panel()
      Stat(
        name: "Tracked workers", symbol: "cpu", value: state.workers.map(String.init) ?? "—",
        detail: Measure.bytes(state.currentMemory) + " memory"
      ).panel()
    }
    if !model.demo {
      ProjectCheckouts(model: model, root: root, state: state)
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .top, spacing: 14) {
          folders.frame(minWidth: 350)
          listeners.frame(minWidth: 305)
        }
        VStack(spacing: 14) {
          folders
          listeners
        }
      }
    } else {
      folders
    }
  }

  private var folders: some View {
    let changes = model.folders(root)
    let largest = state.available ? state.diagnostics?.largestFolders ?? [] : []
    return VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Folder changes").font(.headline)
        Spacer()
        Text(model.range.rawValue).foregroundStyle(Color.muted)
      }
      if !changes.isEmpty || !largest.isEmpty {
        HStack {
          Text("Folder")
          Spacer()
          Text("Change").frame(width: 82, alignment: .trailing)
          Text("On disk").frame(width: 82, alignment: .trailing)
        }.font(.caption.weight(.medium)).foregroundStyle(Color.muted)
        let paths = changes.prefix(5).map(\.id)
        let extra = largest.map(\.path).filter { !paths.contains($0) }
        ForEach((paths + extra).prefix(5), id: \.self) { path in
          Divider()
          Button {
            model.reveal(root, path: path)
          } label: {
            HStack {
              Image(systemName: "folder.fill").foregroundStyle(model.tint(root))
              Text(path.isEmpty ? "Project root" : path).lineLimit(1).truncationMode(.middle)
              Spacer()
              Text(Measure.bytes(changes.first { $0.id == path }?.bytes, signed: true))
                .frame(width: 82, alignment: .trailing)
              Text(diskSize(largest.first { $0.path == path }?.bytes))
                .frame(width: 82, alignment: .trailing)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain).disabled(model.demo).help("Reveal in Finder")
        }
      } else {
        Text("No folder changes observed.").foregroundStyle(Color.muted)
      }
      if state.available && state.history.samples.count > 1 {
        Trend(points: state.history.samples, color: model.tint(root))
      }
      if !model.demo {
        Divider()
        WeeklyStorageRow(week: model.weekly.week(project: root.id), label: "Weekly change")
      }
    }.frame(maxWidth: .infinity, alignment: .leading).panel()
  }

  private var listeners: some View {
    let snapshot = model.workers.snapshot
    let fresh =
      snapshot.map { (-5...30).contains(model.clock.timeIntervalSince($0.observedAt)) } == true
    let rows = model.workers.live.filter {
      $0.projectID == root.id && $0.evidence.budgetEligible && !$0.listeningPorts.isEmpty
    }
    return VStack(alignment: .leading, spacing: 12) {
      HWSectionLink(title: "Listening ports", link: "All ports") {
        if let showPorts { showPorts() } else { model.open(.processes) }
      }
      if root.shared {
        Text("Shared folders do not have assigned workers.").foregroundStyle(Color.muted)
      } else if !fresh {
        Text("Waiting for a current process sample.").foregroundStyle(Color.muted)
      } else if rows.isEmpty {
        Text("No listening ports observed for assigned workers.").foregroundStyle(Color.muted)
      } else {
        ForEach(rows) { process in
          Divider()
          Button {
            model.workers.inspected = ProcessTarget(id: process.id, name: process.name)
          } label: {
            HStack {
              Image(systemName: "antenna.radiowaves.left.and.right").foregroundStyle(Color.current)
              VStack(alignment: .leading, spacing: 3) {
                Text(process.listeningPorts.map { ":\($0)" }.joined(separator: ", ")).bold()
                Text("\(process.name) · PID \(process.id.pid)").font(.callout)
                Text(process.explanation).font(.caption).foregroundStyle(Color.muted)
              }
              Spacer()
              Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain).help("Inspect process")
        }
      }
      if fresh && !root.shared
        && snapshot?.projects.first(where: {
          $0.projectID == root.id
        })?.resourceCoverage != .live
      {
        Text("Port coverage is incomplete.").font(.callout).foregroundStyle(Color.muted)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).panel()
  }
}

struct CheckoutEvidence: Identifiable, Equatable {
  let id: String
  let detail: String

  static func markers(_ paths: [String]) -> [Self] {
    var markers = [String: String]()
    for path in paths {
      let parts = path.split(separator: "/")
      guard let git = parts.firstIndex(of: ".git") else { continue }
      let checkout = parts.prefix(git).joined(separator: "/")
      markers[checkout] = "Git metadata observed"
      if parts.count > git + 2, parts[git + 1] == "worktrees" {
        markers[parts.prefix(git + 3).joined(separator: "/")] = "Linked worktree metadata"
      }
    }
    return markers.sorted { $0.key < $1.key }.map { Self(id: $0.key, detail: $0.value) }
  }
}

private struct ProjectCheckouts: View {
  let model: Monitor
  let root: Root
  let state: ProjectState

  private var evidence: [CheckoutEvidence] {
    let folders = state.diagnostics?.largestFolders.map(\.path) ?? []
    var rows = CheckoutEvidence.markers(
      folders + state.changes.compactMap { $0.id.contains(".git") ? $0.id : nil })
    for item in model.reclaim.current(model)?.locations ?? []
    where item.category == .worktrees && Measure.contains(item.path, root: root.path) {
      let path = String(item.path.dropFirst(root.path.count + 1))
      if !rows.contains(where: { $0.id == path }) {
        rows.append(
          CheckoutEvidence(id: path, detail: "Possible worktree or submodule · Last review"))
      }
    }
    return rows
  }

  var body: some View {
    let rows = evidence
    VStack(alignment: .leading, spacing: 12) {
      HWSectionLink(title: "Git checkouts", link: "Developer storage") { model.open(.storage) }
      if rows.isEmpty {
        Text(
          "No Git metadata observed. Use Check storage in Developer storage to look for worktrees."
        )
        .foregroundStyle(Color.muted)
      } else {
        ForEach(rows) { row in
          Divider()
          Button {
            model.reveal(root, path: row.id)
          } label: {
            HStack {
              Image(systemName: "arrow.triangle.branch").foregroundStyle(Color.current)
              Text(row.id.isEmpty ? root.name : row.id).lineLimit(1).truncationMode(.middle)
              Spacer()
              Text(row.detail).foregroundStyle(Color.muted)
              Image(systemName: "arrow.up.right.square").foregroundStyle(Color.current)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain).help("Reveal in Finder")
        }
      }
    }.frame(maxWidth: .infinity, alignment: .leading).panel()
  }
}
