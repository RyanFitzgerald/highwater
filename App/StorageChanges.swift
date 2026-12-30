import HighwaterCore
import SwiftUI

struct StorageChangeGroup: Identifiable {
  static let groupLimit = 10
  static let pathLimit = 8

  let id: String
  let bytes: Int64
  let paths: [String: Int64]

  var title: String {
    switch id {
    case "": "Project root"
    case ".git": "Git metadata (.git)"
    default: id
    }
  }

  var canExpand: Bool { paths.count > 1 || paths[id] == nil }

  // Only sort individual paths when the user opens this folder.
  var visiblePaths: ArraySlice<(key: String, value: Int64)> {
    paths.sorted {
      $0.value.magnitude == $1.value.magnitude
        ? $0.key < $1.key : $0.value.magnitude > $1.value.magnitude
    }.prefix(Self.pathLimit)
  }

  static func groups(for state: ProjectState, since start: Date) -> [Self] {
    guard state.available else { return [] }
    var totals = [String: Int64]()
    for change in state.changes where change.date >= start {
      totals[change.id, default: 0] += change.bytes
    }
    // Keep distinct paths that offset each other, even if their folder has no net change.
    var folders = [String: [String: Int64]]()
    for (path, bytes) in totals where bytes != 0 {
      let folder = String(path.prefix { $0 != "/" })
      folders[folder, default: [:]][path] = bytes
    }
    return folders.map { id, paths in
      Self(id: id, bytes: paths.values.reduce(0, +), paths: paths)
    }.sorted {
      $0.bytes.magnitude == $1.bytes.magnitude
        ? $0.id < $1.id : $0.bytes.magnitude > $1.bytes.magnitude
    }
  }
}

extension ProjectState {
  var storageDetailIncomplete: Bool { truncated || diagnostics?.detailTruncated == true }

  var storageStatus: String? {
    guard let label = storageRowStatus else { return nil }
    guard health == "Warming", let scannedBytes else { return label }
    return label + " · " + Measure.bytes(scannedBytes) + " so far"
  }
  var storageRowStatus: String? {
    if available { return storageDetailIncomplete ? "Some folder changes are missing." : nil }
    guard health == "Warming" || health == "Stale" else { return health }
    let label = health == "Stale" ? "Stale · Checking again" : "Scanning"
    let count = directories == 1 ? "1 folder" : "\(directories.formatted()) folders"
    return directories > 0 ? "\(label) · \(count)" : "\(label)…"
  }
}

struct StorageChanges: View {
  @Bindable var model: Monitor
  @State private var projectID: String?
  @State private var folderID: String?

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        SortHeader("Project", .name, $model.storageOrder).padding(.leading, 20)
        SortHeader("Disk used", .disk, $model.storageOrder, 100)
        SortHeader(
          model.range == .mark ? "Since mark" : "Change · " + model.range.rawValue, .change,
          $model.storageOrder, 108)
        Color.clear.frame(width: 22)
      }.font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.muted)
        .frame(height: 34).padding(.horizontal, 16).background(Color.tableHeading)
      ForEach(model.sortedProjects(model.storageOrder)) { root in
        Divider()
        project(root, state: model.states[root.id] ?? ProjectState())
      }
    }.panel(0)
  }

  @ViewBuilder private func project(_ root: Root, state: ProjectState) -> some View {
    let open = projectID == root.id
    let delta = model.delta(root)
    HStack(spacing: 10) {
      Button {
        projectID = open ? nil : root.id
        folderID = nil
      } label: {
        HStack(spacing: 10) {
          chevron(open)
          VStack(alignment: .leading, spacing: 3) {
            FolderName(model: model, root: root)
            if let status = state.storageRowStatus {
              Text(status).font(.callout).foregroundStyle(Color.muted)
            }
          }
          Spacer(minLength: 0)
          Text(state.diskLabel).help(state.diskHelp)
            .frame(width: 100, alignment: .trailing)
          change(delta)
        }.padding(.vertical, 9).contentShape(Rectangle())
      }.buttonStyle(InspectRowStyle()).accessibilityValue(open ? "Expanded" : "Collapsed")
      reveal(root)
    }.padding(.horizontal, 16).background(open ? Color.current.opacity(0.06) : .clear)
    if open {
      if !state.available {
        note(state.reason ?? "Folder changes are unavailable until the next complete scan.")
      } else if model.range == .mark && model.safety.mark == nil {
        note("Set a mark to track folder changes.")
      } else {
        let groups = StorageChangeGroup.groups(for: state, since: model.beginning)
        if delta == nil && model.range == .mark {
          note("No project size was recorded at the mark.")
        }
        if groups.isEmpty {
          note(
            state.storageDetailIncomplete || (delta ?? 0) != 0
              ? "No folder details are available for this interval."
              : "No measured folder changes in this interval.")
        }
        ForEach(groups.prefix(StorageChangeGroup.groupLimit)) { group in
          folder(group, root: root)
        }
        if groups.count > StorageChangeGroup.groupLimit {
          note(
            "Showing the \(StorageChangeGroup.groupLimit) largest net changes in \(groups.count) folders."
          )
        }
      }
    }
  }

  @ViewBuilder private func folder(_ group: StorageChangeGroup, root: Root) -> some View {
    let open = group.canExpand && folderID == group.id
    HStack(spacing: 10) {
      if group.canExpand {
        Button {
          folderID = open ? nil : group.id
        } label: {
          HStack(spacing: 10) {
            chevron(open)
            Text(group.title).lineLimit(1).truncationMode(.middle).help(group.title)
            Spacer(minLength: 0)
            Text(group.paths.count == 1 ? "1 path" : "\(group.paths.count) paths")
              .font(.callout).foregroundStyle(Color.muted)
            change(group.bytes)
          }.frame(minHeight: 32).contentShape(Rectangle())
        }.buttonStyle(InspectRowStyle()).accessibilityValue(open ? "Expanded" : "Collapsed")
      } else {
        Text(group.title).lineLimit(1).truncationMode(.middle).help(group.title).padding(
          .leading, 20)
        Spacer(minLength: 0)
        change(group.bytes)
      }
      reveal(root, path: group.id)
    }.frame(minHeight: 32).padding(.leading, 36).padding(.trailing, 16)
    if open {
      let paths = group.visiblePaths
      ForEach(paths, id: \.key) { path, bytes in
        HStack(spacing: 10) {
          Text(path).lineLimit(1).truncationMode(.middle).help(path)
          Spacer(minLength: 0)
          change(bytes)
          reveal(root, path: path)
        }.font(.callout).frame(minHeight: 28).padding(.leading, 76).padding(.trailing, 16)
      }
      if paths.count < group.paths.count {
        note("Showing the \(paths.count) largest changes in \(group.paths.count) paths.")
      }
    }
  }

  private func chevron(_ open: Bool) -> some View {
    Image(systemName: open ? "chevron.down" : "chevron.right")
      .font(.system(size: 10, weight: .bold)).foregroundStyle(Color.muted).frame(width: 10)
  }

  private func change(_ bytes: Int64?) -> some View {
    Text(Measure.bytes(bytes, signed: true)).frame(width: 108, alignment: .trailing)
  }

  private func note(_ message: String) -> some View {
    Text(message).font(.callout).foregroundStyle(Color.muted)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.leading, 56).padding(.trailing, 16).padding(.vertical, 8)
  }

  private func reveal(_ root: Root, path: String = "") -> some View {
    Button {
      model.reveal(root, path: path)
    } label: {
      Image(systemName: "arrow.up.right.square").frame(width: 22, height: 22)
    }.buttonStyle(.plain).disabled(model.demo).help("Reveal in Finder")
      .accessibilityLabel("Reveal " + (path.isEmpty ? model.title(root) : path) + " in Finder")
  }
}
