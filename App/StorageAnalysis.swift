import AppKit
import DiskKit
import HighwaterCore
import InvestigationKit
import SwiftUI

@MainActor @Observable final class StorageAnalysis {
  private(set) var report: StorageReport?
  private(set) var progress: StorageProgress?
  private(set) var scanning: URL?
  private(set) var error: String?
  @ObservationIgnored private var token: UUID?
  @ObservationIgnored private var task: Task<Void, Never>?

  func start(_ url: URL) {
    guard scanning == nil else { return }
    let id = UUID()
    token = id
    scanning = url
    error = nil
    let update: @Sendable (StorageProgress) -> Void = { [weak self] value in
      Task { @MainActor in
        if self?.token == id { self?.progress = value }
      }
    }
    task = Task.detached(priority: .medium) { [weak self] in
      let result = try? StorageReport.scan(url, progress: update)
      guard !Task.isCancelled else { return }
      await self?.finish(result, id: id)
    }
  }

  private func finish(_ result: StorageReport?, id: UUID) {
    guard token == id else { return }
    if let result {
      report = result
    } else {
      error = "Couldn’t scan this location. Choose a readable folder on a local disk."
    }
    stop()
  }

  func stop() {
    token = nil
    task?.cancel()
    task = nil
    scanning = nil
    progress = nil
  }

  func clear() {
    stop()
    report = nil
    error = nil
  }

  func choose() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.prompt = "Scan folder"
    panel.begin { [weak self] answer in
      if answer == .OK, let url = panel.url { self?.start(url) }
    }
  }
}

struct StorageExplorer: View {
  let scan: StorageAnalysis
  private let mac = URL(fileURLWithPath: "/", isDirectory: true)
  private let home = FileManager.default.homeDirectoryForCurrentUser

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 10) {
        Image(systemName: "chart.bar.xaxis").foregroundStyle(Color.current)
        Text("Disk usage").font(.system(size: 15, weight: .semibold))
        Spacer()
        if scan.scanning != nil {
          ProgressView().controlSize(.small)
          Button("Cancel") { scan.stop() }.buttonStyle(HWButton())
        } else {
          Button {
            scan.start(scan.report.map { URL(fileURLWithPath: $0.root, isDirectory: true) } ?? mac)
          } label: {
            Label(
              scan.report == nil ? "Scan Mac" : "Scan again",
              systemImage: scan.report == nil ? "internaldrive" : "arrow.clockwise")
          }.buttonStyle(HWButton(primary: scan.report == nil))
          Menu {
            Button("Scan Mac") { scan.start(mac) }
            Button("Scan Home folder") { scan.start(home) }
            Button("Choose folder…") { scan.choose() }
            if scan.report != nil {
              Divider()
              Button("Clear results") { scan.clear() }
            }
          } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 16)).frame(
              width: 24, height: 24)
          }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Choose a scan location or clear results").accessibilityLabel("Scan options")
        }
      }
      if let error = scan.error { Text(error).foregroundStyle(Color.amber) }
      if let url = scan.scanning {
        let p = scan.progress
        Text(
          "Scanning " + (url.path == "/" ? "the startup disk" : url.lastPathComponent) + "  ·  "
            + Measure.bytes(p?.bytes) + " measured"
        )
        .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
        if let p {
          Text(
            "\(p.files.formatted()) files  ·  \(p.folders.formatted()) folders  ·  \(p.skipped.formatted()) skipped"
          )
          .foregroundStyle(Color.muted).font(.callout)
          Text(shortPath(p.path)).font(.caption).foregroundStyle(Color.muted).lineLimit(1)
            .truncationMode(.middle)
          SourceBars(totals: p)
          ForEach(sortedCategories(p).prefix(5), id: \.self) { category in
            HStack {
              Image(systemName: category.symbol).foregroundStyle(category.tint).frame(width: 18)
              Text(category.rawValue)
              Spacer()
              Text(Measure.bytes(p.categories[category]))
            }.monospacedDigit()
          }
        }
        Text("You can use other tabs during the scan.").font(.callout).foregroundStyle(Color.muted)
      } else if let report = scan.report {
        StorageResults(report: report).id(report.completed)
      } else {
        Text(
          "Find the largest apps, developer tools, folders and files on your startup disk. Use the menu to scan a single folder instead."
        )
        .foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
        Label(
          "Reads names and sizes once. macOS may ask for access. Results stay in memory.",
          systemImage: "lock"
        )
        .foregroundStyle(Color.muted).font(.callout).fixedSize(horizontal: false, vertical: true)
      }
    }.panel()
  }
}

private func shortPath(_ path: String) -> String {
  let home = FileManager.default.homeDirectoryForCurrentUser.path
  if path == home { return "~" }
  return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
}

extension StorageCategory {
  fileprivate var tint: Color {
    switch self {
    case .applications, .homebrew, .documents: .current
    case .appData, .dependencies, .media: .lagoon
    case .xcode, .models, .virtualMachines, .cloud: .violet
    case .caches, .builds, .downloads: .orange
    case .git, .trash: .pink
    case .system, .other: .muted
    }
  }
}

private func sortedCategories(_ totals: StorageProgress) -> [StorageCategory] {
  StorageCategory.allCases.filter { (totals.categories[$0] ?? 0) > 0 }
    .sorted { (totals.categories[$0] ?? 0) > (totals.categories[$1] ?? 0) }
}

private struct SourceBars: View {
  let totals: StorageProgress
  var body: some View {
    GeometryReader { geo in
      HStack(spacing: 0) {
        ForEach(sortedCategories(totals), id: \.self) { category in
          let size = totals.categories[category] ?? 0
          category.tint.frame(width: geo.size.width * CGFloat(size) / CGFloat(max(1, totals.bytes)))
            .overlay(alignment: .trailing) { Color.sheet.frame(width: 1) }
            .help(category.rawValue + " · " + Measure.bytes(size))
        }
      }
    }.frame(height: 9).background(Color.muted.opacity(0.12)).clipShape(Capsule())
  }
}

private struct StorageResults: View {
  let report: StorageReport
  enum Mode { case sources, folders, files }
  @State private var mode = Mode.sources
  @State private var source: StorageCategory?
  @State private var trail = [String]()
  @State private var order = TableOrder(column: .disk)
  @State private var showAll = false

  private struct Row: Identifiable {
    let title: String
    let size: Int64
    let item: StorageItem?
    let category: StorageCategory?
    var id: String { item?.path ?? title }
    var symbol: String { category?.symbol ?? (item?.folder == true ? "folder.fill" : "doc.fill") }
    var color: Color { category?.tint ?? (item?.folder == true ? .current : .lagoon) }
  }
  private var totals: StorageProgress { report.totals }
  private var scope: String {
    if report.root == "/" { return "Startup disk" }
    if shortPath(report.root) == "~" { return "Home folder" }
    return (report.root as NSString).lastPathComponent
  }
  private var isCategories: Bool { mode == .sources && source == nil }
  private var base: Int64 {
    if let folder = trail.last { return report.children[folder]?.bytes ?? 0 }
    if let source { return totals.categories[source] ?? 0 }
    return totals.bytes
  }
  private var rows: [Row] {
    let rows: [Row]
    if isCategories {
      rows = sortedCategories(totals).map {
        Row(title: $0.rawValue, size: totals.categories[$0] ?? 0, item: nil, category: $0)
      }
    } else {
      let items: [StorageItem]
      if mode == .files {
        items = report.largestFiles
      } else if let source, trail.isEmpty {
        items = report.sources[source] ?? []
      } else {
        items = report.children[trail.last ?? report.root]?.items ?? []
      }
      rows = items.map {
        let title = $0.path == "/" ? "Startup disk" : ($0.path as NSString).lastPathComponent
        return Row(title: title, size: $0.bytes, item: $0, category: nil)
      }
    }
    if order.column == .name { return order.sorted(rows) { $0.title.lowercased() } }
    return order.sorted(rows) { $0.size }
  }
  private func resetOrder() {
    showAll = false
    order = TableOrder(column: .disk)
  }
  private func reveal(_ path: String) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
  }
  var body: some View {
    HStack {
      Text(scope).lineLimit(1).truncationMode(.middle).help(report.root)
      Text("·").foregroundStyle(Color.muted)
      Text(Measure.bytes(totals.bytes) + " measured").fontWeight(.semibold).fixedSize()
      Spacer()
      Text(report.completed.formatted(date: .abbreviated, time: .shortened))
        .foregroundStyle(Color.muted).font(.callout).fixedSize()
    }
    SourceBars(totals: totals)
    if totals.bytes > 0 {
      let categories = sortedCategories(totals)
      LazyVGrid(columns: [GridItem(.adaptive(minimum: 162), alignment: .leading)], spacing: 6) {
        ForEach(categories.prefix(6), id: \.self) { category in
          HStack(spacing: 6) {
            Circle().fill(category.tint).frame(width: 8, height: 8)
            Text(category.rawValue).lineLimit(1)
            Text(Double(totals.categories[category] ?? 0) / Double(totals.bytes),
                 format: .percent.precision(.fractionLength(1))).monospacedDigit()
          }.font(.callout).foregroundStyle(Color.muted)
            .help(category.rawValue + " · Share of measured allocation")
        }
      }
    }
    HStack {
      Segments(
        options: [(.sources, "Sources"), (.folders, "Folders"), (.files, "Largest files")],
        selection: $mode
      )
      .onChange(of: mode) {
        source = nil
        trail = []
        resetOrder()
      }
      Spacer()
      if totals.skipped > 0 {
        Label("\(totals.skipped.formatted()) skipped", systemImage: "exclamationmark.triangle")
          .foregroundStyle(Color.amber).font(.callout)
      }
    }
    if source != nil || !trail.isEmpty {
      HStack {
        Button {
          if !trail.isEmpty { trail.removeLast() } else { source = nil }
          resetOrder()
        } label: {
          Label("Back", systemImage: "chevron.left")
        }
        .buttonStyle(.plain).foregroundStyle(Color.activeText)
        Divider().frame(height: 16)
        Text(trail.last.map(shortPath) ?? source?.rawValue ?? scope)
          .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
        Spacer()
        Text(Measure.bytes(base)).fontWeight(.medium)
      }
    }
    let entries = rows
    let largest = max(1, base)
    if entries.isEmpty {
      Text("No allocated files found in the locations Highwater could read.").foregroundStyle(
        Color.muted)
    } else {
      VStack(spacing: 0) {
        HStack(spacing: 10) {
          SortHeader(isCategories ? "Source" : mode == .files ? "File" : "Location", .name, $order)
          SortHeader("Disk used", .disk, $order, 90)
          Color.clear.frame(width: 22)
        }.font(.callout.weight(.medium)).frame(height: 30).padding(.horizontal, 12).background(
          Color.tableHeading)
        ForEach(entries.prefix(showAll ? entries.count : 8)) { row in
          Divider()
          entry(row, largest: largest)
        }
      }.clipShape(RoundedRectangle(cornerRadius: 9)).overlay(
        RoundedRectangle(cornerRadius: 9).strokeBorder(Color.rule))
      if entries.count > 8 {
        Button(showAll ? "Show fewer" : "Show all \(entries.count) results") { showAll.toggle() }
          .buttonStyle(.link)
      }
      if isCategories && report.root == "/" {
        Text(
          "Measured files can differ from disk usage. Snapshots and protected files can use additional space."
        )
        .font(.callout).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
      } else if !isCategories {
        Text(
          mode == .files
            ? "Up to 100 largest files by allocated size."
            : source != nil && trail.isEmpty
              ? "Up to 50 locations. Sizes count only this source. Open a folder for its largest items across all sources."
              : "Up to 30 largest items per folder. Use the Finder button to see the full list."
        )
        .font(.callout).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
      }
    }
    DisclosureGroup(
      "Scan details · \(totals.files.formatted()) files · \(totals.folders.formatted()) folders"
    ) {
      VStack(alignment: .leading, spacing: 6) {
        Text(
          "The estimate covers accessible files on this volume. Snapshots, other volumes and cloud placeholders are excluded. Copies may share space."
        )
        if report.linkLimitReached { Text("Some hard links may count more than once.") }
        if totals.skipped > 0 {
          Text(
            "Highwater skipped locations it couldn’t read. These include protected or changing folders. Some examples follow."
          )
          ForEach(report.skippedPaths, id: \.self) { path in
            Text(shortPath(path)).lineLimit(1).truncationMode(.middle).help(path)
          }
        }
        Text("Results stay in memory until you clear them or quit Highwater.")
      }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
    }.font(.callout).foregroundStyle(Color.muted)
  }

  private func entry(_ row: Row, largest: Int64) -> some View {
    let item = row.item
    let open = item == nil || (item?.folder == true && report.children[row.id] != nil)
    let fraction = CGFloat(row.size) / CGFloat(max(1, largest))
    return HStack(spacing: 10) {
      Button {
        if let category = row.category {
          source = category
          resetOrder()
        } else if let item {
          if open {
            trail.append(item.path)
            resetOrder()
          } else {
            reveal(item.path)
          }
        }
      } label: {
        HStack(spacing: 10) {
          Image(systemName: row.symbol).foregroundStyle(row.color).frame(width: 18)
          VStack(alignment: .leading, spacing: 3) {
            Text(row.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            if let item, mode == .files || (source != nil && trail.isEmpty) {
              Text(shortPath(item.path)).font(.caption).foregroundStyle(Color.muted).lineLimit(1)
                .truncationMode(.middle)
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
          if open && item != nil {
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(Color.muted)
          }
          GeometryReader { geo in
            Capsule().fill(Color.muted.opacity(0.12)).overlay(alignment: .leading) {
              Capsule().fill(row.color).frame(width: max(2, geo.size.width * min(1, fraction)))
            }
          }.frame(maxWidth: 128).frame(height: 6).accessibilityHidden(true)
          Text(Measure.bytes(row.size)).monospacedDigit().fontWeight(.medium).frame(
            width: 90, alignment: .trailing
          )
          .help(row.size.formatted() + " bytes")
        }.frame(minHeight: 36).padding(.vertical, 2).contentShape(Rectangle())
      }.buttonStyle(InspectRowStyle()).help(item?.path ?? "Show locations")
      if let item {
        Button {
          reveal(item.path)
        } label: {
          Image(systemName: "arrow.up.right.square").frame(width: 22, height: 24)
        }.buttonStyle(.plain).foregroundStyle(Color.activeText).help("Reveal in Finder")
          .accessibilityLabel("Reveal " + row.title + " in Finder")
      } else {
        Button {
          source = row.category
          resetOrder()
        } label: {
          Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(Color.muted)
            .frame(width: 22, height: 24)
        }.buttonStyle(.plain).accessibilityLabel("Show " + row.title)
      }
    }.padding(.horizontal, 12)
  }
}
