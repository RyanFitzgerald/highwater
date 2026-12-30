import HighwaterCore
import SwiftUI

@main
struct HighwaterApp: App {
  @State private var model = Monitor()
  @AppStorage("menuDisplay") private var display = "health"
  @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

  var body: some Scene {
    MenuBarExtra {
      Popover(model: model)
    } label: {
      let value = model.menuReading(display)
      HStack(spacing: 3) {
        Image(nsImage: MenuArtwork.image(model.symbol)).renderingMode(.template)
          .frame(width: 22, height: 18)
        if let value { Text(value).monospacedDigit() }
      }.accessibilityElement(children: .ignore)
        .accessibilityLabel(model.status + (value.map { ", " + display + " " + $0 } ?? ""))
        .onAppear { model.start() }
    }.menuBarExtraStyle(.window)
  }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationDidFinishLaunching(_ notification: Notification) {
    Monitor.current?.start()
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    Monitor.current?.open()
    return true
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let model = Monitor.current else { return .terminateNow }
    model.timer?.cancel()
    // AppKit waits in a modal run loop. A main-actor task can stay queued until
    // that loop ends, especially when termination starts in another Swift task.
    let monitor = model.transfers.monitor
    Task.detached(priority: .userInitiated) {
      await monitor.shutdown()
      RunLoop.main.perform(inModes: [.modalPanel, .default, .common]) {
        MainActor.assumeIsolated { NSApp.reply(toApplicationShouldTerminate: true) }
      }
    }
    return .terminateLater
  }
  func applicationWillTerminate(_ notification: Notification) {
    guard let model = Monitor.current else { return }
    model.shutdown()
    if model.benchmark { try? FileManager.default.removeItem(at: model.support) }
  }
}

// Keep the system status item width constant when the severity changes.
@MainActor enum MenuArtwork {
  private static var images = [String: NSImage]()
  static func scaledSize(_ original: NSSize) -> NSSize {
    NSSize(width: original.width * 0.85, height: original.height * 0.85)
  }
  static func image(_ name: String) -> NSImage {
    if let cached = images[name] { return cached }
    guard let original = NSImage(named: name) else {
      return NSImage(size: NSSize(width: 22, height: 18))
    }
    let size = scaledSize(original.size)
    let template = NSImage(size: NSSize(width: 22, height: 18), flipped: false) { rect in
      let target = NSRect(
        x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width,
        height: size.height)
      original.draw(
        in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
        hints: [.interpolation: NSImageInterpolation.high.rawValue])
      return true
    }
    template.isTemplate = true
    images[name] = template
    return template
  }
}
