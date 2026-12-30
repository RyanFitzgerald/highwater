import HighwaterCore
import InvestigationKit
import SwiftUI

struct VolumePanel: View {
  let model: Monitor
  let volume: Capacity
  var body: some View {
    let history = model.safety.available[volume.id] ?? Series()
    let decision = model.safety.decisions[volume.id]
    let reserve = decision?.reserveBytes ?? (Int64(model.safety.reserves[volume.id] ?? 10) << 30)
    let start =
      model.range.seconds.map { model.clock.addingTimeInterval(-$0) } ?? model.safety.mark?.at
      ?? model.clock
    let points = history.samples.filter { $0.date >= start }
    let delta = history.delta(
      model.range, now: model.clock, mark: model.safety.mark?.volumes[volume.id])
    VStack(alignment: .leading, spacing: 15) {
      HStack {
        Image(systemName: "internaldrive").foregroundStyle(Color.current)
        Text(volume.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
        if volume.home { Text("Home volume").foregroundStyle(Color.muted).font(.callout) }
        Spacer()
        if let total = volume.totalBytes, let free = volume.bytes, total > 0 {
          Text(Measure.bytes(max(0, total - free)) + " of " + Measure.bytes(total) + " used")
            .foregroundStyle(Color.muted)
        }
      }
      if let total = volume.totalBytes, let free = volume.bytes, total > 0 {
        let fraction = min(1, max(0, 1 - CGFloat(free) / CGFloat(total)))
        GeometryReader { proxy in
          ZStack(alignment: .leading) {
            Color.muted.opacity(0.15)
            (free <= reserve ? Color.amber : Color.current).frame(
              width: proxy.size.width * fraction)
            Color.ink.frame(width: 2).offset(
              x: max(0, proxy.size.width * (1 - CGFloat(reserve) / CGFloat(total)) - 2))
          }
        }.frame(height: 9).clipShape(Capsule()).help("The marker shows the low space threshold.")
      }
      if volume.home && !model.demo {
        HStack {
          if let report = model.storageAnalysis.report, report.root == "/" {
            Label(report.totals.skipped > 0 ? "Partial scan" : "Last scan", systemImage: "clock")
              .foregroundStyle(report.totals.skipped > 0 ? Color.amber : Color.muted)
            Text(report.completed.formatted(date: .abbreviated, time: .shortened))
              .foregroundStyle(Color.muted)
          } else {
            Text("Allocation can include shared blocks and snapshots.").foregroundStyle(Color.muted)
          }
          Spacer()
          Button { model.open(.reclaim) } label: {
            Label("Review cleanup", systemImage: "square.2.layers.3d")
          }.buttonStyle(HWButton()).fixedSize()
        }.font(.callout)
      }
      HStack(spacing: 18) {
        Stat(
          name: "Available", symbol: "internaldrive", value: Measure.bytes(volume.bytes),
          detail: volume.bytes.map {
            $0 <= reserve ? "Below reserve" : Measure.bytes($0 - reserve) + " above reserve"
          } ?? "No reading")
        Divider()
        Stat(
          name: "Reserve", symbol: "shield", value: Measure.bytes(reserve),
          detail: decision?.etaMinutes.map { "About \($0) min to reserve" }
            ?? "Low space threshold", color: .violet)
        Divider()
        Stat(
          name: "Free space change", symbol: "waveform.path.ecg",
          value: Measure.bytes(
            volume.bytes == nil || (points.count < 2 && model.range != .mark) ? nil : delta,
            signed: true), detail: model.range.rawValue, color: .lagoon,
          points: points.count > 1 ? points : [])
      }.fixedSize(horizontal: false, vertical: true)
    }.panel()
    if volume.home && !model.demo { WeeklyStoragePanel(model: model) }
  }
}

struct WeeklyStorageRow: View {
  let week: StorageWeek
  let label: String

  var body: some View {
    HStack(spacing: 12) {
      Text(label).lineLimit(1).truncationMode(.middle)
      Spacer()
      Text("\(week.days.count) of 7 days").foregroundStyle(Color.muted)
      Text(week.available
        ? week.change.map { Measure.bytes($0, signed: true) } ?? "No baseline"
        : "No reading")
        .fontWeight(.medium).frame(minWidth: 108, alignment: .trailing)
    }.font(.callout).monospacedDigit().accessibilityElement(children: .combine)
  }
}

private struct WeeklyStoragePanel: View {
  let model: Monitor

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label("Weekly storage changes", systemImage: "calendar").font(.headline)
      WeeklyStorageRow(week: model.weekly.week(project: nil), label: "Home volume · Free space")
      if !model.roots.isEmpty {
        Divider()
        Text("Project size").font(.callout.weight(.medium)).foregroundStyle(Color.muted)
        ForEach(model.roots.prefix(128)) { root in
          Button {
            model.open(.projects, root: root)
          } label: {
            HStack {
              WeeklyStorageRow(week: model.weekly.week(project: root.id), label: model.title(root))
              Image(systemName: "chevron.right").font(.caption).foregroundStyle(Color.muted)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain)
        }
      }
      Text("Changes compare the first day with a reading to today. Missing days do not count.")
        .font(.callout).foregroundStyle(Color.muted)
    }.panel()
  }
}

struct CacheCheck: View {
  let model: Monitor
  @State private var request: UUID?
  @State private var results: [String: Int64]?
  @State private var pathsVisible = false
  private let dirs = [
    ("Xcode", "Library/Developer/Xcode/DerivedData"),
    ("SwiftPM", "Library/Caches/org.swift.swiftpm"),
    ("npm", ".npm/_cacache"),
    ("Homebrew", "Library/Caches/Homebrew"),
    ("pip", "Library/Caches/pip"),
  ]
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Image(systemName: "shippingbox").foregroundStyle(Color.current)
        Text("Developer caches").font(.system(size: 15, weight: .semibold))
        Spacer()
        if request != nil {
          ProgressView().controlSize(.small)
          Button("Cancel") { request = nil }
        } else {
          Button(results == nil ? "Check caches" : "Check again") {
            results = nil
            request = UUID()
          }.buttonStyle(HWButton())
        }
      }
      Text(
        "Check Xcode, SwiftPM, npm, Homebrew and pip once. This reads file sizes without adding watches or deleting files."
      ).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
      if let results {
        ForEach(dirs.sorted { (results[$0.1] ?? -1) > (results[$1.1] ?? -1) }, id: \.1) {
          name, path in
          Divider()
          HStack {
            Text(name).fontWeight(.medium).frame(width: 80, alignment: .leading)
            Text("~/" + path).font(.callout).foregroundStyle(Color.muted).lineLimit(1)
              .truncationMode(.middle)
            Spacer()
            Text(Measure.bytes(results[path])).fontWeight(.medium)
            Button {
              NSWorkspace.shared.activateFileViewerSelecting([
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(path)
              ])
            } label: {
              Image(systemName: "arrow.up.right.square")
            }
            .buttonStyle(.plain).disabled(results[path] == nil).accessibilityLabel(
              "Reveal " + name + " in Finder")
          }.frame(minHeight: 23)
        }
        Text(
          "Allocated size is an estimate. A dash means the folder is absent, unavailable or the check was incomplete."
        ).font(.callout).foregroundStyle(Color.muted)
      } else {
        DisclosureGroup("Folders to check", isExpanded: $pathsVisible) {
          ForEach(dirs, id: \.1) { _, path in
            Text("~/" + path).font(.callout).foregroundStyle(Color.muted).frame(
              maxWidth: .infinity, alignment: .leading
            ).padding(.top, 4)
          }
        }
      }
    }.panel().task(id: request) {
      guard let key = request else { return }
      let choices = dirs.map { $0.1 }
      let task = Task.detached(priority: .utility) {
        var sizes = [String: Int64]()
        for path in choices {
          try Task.checkCancellation()
          let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(path)
          let root = StorageRoot(id: path, path: url.path, shared: true)
          let inventory = try await StorageInventory.inspect(roots: [root], entryLimit: 100_000)
          sizes[path] = inventory.allocatedByRoot[path]
        }
        return sizes
      }
      let sizes = await withTaskCancellationHandler {
        try? await task.value
      } onCancel: {
        task.cancel()
      }
      guard !Task.isCancelled, key == request else { return }
      results = sizes
      request = nil
    }
  }
}
