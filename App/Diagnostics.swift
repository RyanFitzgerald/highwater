import AppKit
import DiskKit
import HighwaterCore
import PlatformKit
import SwiftUI

struct Diagnostics: View {
  let model: Monitor
  @State private var showing = false
  var body: some View {
    DisclosureGroup(isExpanded: $showing) {
      if showing {
        VStack(alignment: .leading, spacing: 12) {
          PlatformDiagnosticsView(monitor: model.platform)
          Divider()
          Text("Monitoring").font(.headline)
          LabeledContent(
            "Process sample",
            value: model.workers.tickCost.map { String(format: "%.1f ms", $0 * 1000) } ?? "Waiting")
          LabeledContent(
            "Coverage", value: model.workers.snapshot?.coverage.rawValue.capitalized ?? "Waiting")
          LabeledContent("Notifications requested", value: String(model.safety.notices))
          LabeledContent(
            "Network helper",
            value: model.transfers.latest?.coverage.rawValue.capitalized ?? "Disabled")
          LabeledContent("Helper retries", value: String(model.transfers.latest?.retries ?? 0))
          let diagnostics = model.states.compactMap { $0.value.diagnostics }
          let db = diagnostics.map(\.databaseBytes).max() ?? 0
          let wal = diagnostics.map(\.walBytes).max() ?? 0
          LabeledContent("Disk index · WAL", value: Measure.bytes(db) + " · " + Measure.bytes(wal))
          LabeledContent("History", value: Measure.bytes(model.safety.usage))
          if db + wal + (model.safety.usage ?? 0) > 128 << 20 {
            Label("Storage exceeds the 128 MiB target.", systemImage: "exclamationmark.triangle")
              .foregroundStyle(Color.amber)
          }
          ForEach(model.roots) { root in
            if let state = model.states[root.id], let info = state.diagnostics {
              Divider()
              FolderName(model: model, root: root)
              LabeledContent(
                state.health,
                value: state.updated.map { Measure.age($0, now: model.clock) + " ago" }
                  ?? "No update")
              LabeledContent(
                "Scan",
                value: String(format: "%.2f s", info.scanSeconds)
                  + (info.indexedFiles.map { " · " + $0.formatted() + " files" } ?? "")
                  + " · " + state.directories.formatted() + " folders")
              LabeledContent(
                "Queued · Coalesced · Lost",
                value: "\(info.queueDepth) · \(info.coalesced) · \(info.lost)")
              LabeledContent("Reconciliations", value: String(info.reconciliations))
              if info.memoryOnly { Text("Index in memory only.") }
              if info.detailTruncated || state.truncated { Text("Some detail was discarded.") }
            }
          }
        }.labeledContentStyle(DetailRowStyle()).padding(.top, 12)
      }
    } label: {
      SettingsTitle(title: "Diagnostics", icon: "waveform.path.ecg")
    }.panel()
  }
}

// Remove the hosting tree on close. The app, alert rules and samples remain live.
@MainActor @Observable final class InspectorDelegate: NSObject, NSWindowDelegate {
  private(set) var controlsWidth: CGFloat = 0
  private var controlCenter: CGFloat = 35
  var headerCenter: CGFloat { hasControls ? controlCenter : 35 }
  var hasControls: Bool { controlsWidth > 0 }
  func update(_ window: NSWindow) {
    guard !window.styleMask.contains(.fullScreen),
      let zoom = window.standardWindowButton(.zoomButton)
    else {
      controlsWidth = 0
      return
    }
    let bounds = zoom.convert(zoom.bounds, to: nil)
    let center = window.frame.height - bounds.midY
    controlCenter = min(35, max(23, center))
    controlsWidth = max(72, ceil(bounds.maxX))
  }
  func windowDidResize(_ notification: Notification) {
    if let window = notification.object as? NSWindow { update(window) }
  }
  func windowDidEnterFullScreen(_ notification: Notification) { controlsWidth = 0 }
  func windowDidExitFullScreen(_ notification: Notification) { windowDidResize(notification) }
  func windowDidBecomeKey(_ notification: Notification) { windowDidResize(notification) }

  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow else { return }
    window.contentView = nil
  }
}
