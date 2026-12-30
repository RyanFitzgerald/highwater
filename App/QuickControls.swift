import Carbon.HIToolbox
import SwiftUI

enum AppAppearance: String, CaseIterable {
  case system = "System"
  case light = "Light"
  case dark = "Dark"

  @MainActor func apply() {
    switch self {
    case .system: NSApp.appearance = nil
    case .light: NSApp.appearance = NSAppearance(named: .aqua)
    case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
    }
  }
}

struct SearchShortcut: Codable, Equatable {
  var code = UInt32(kVK_ANSI_H)
  var modifiers = UInt32(cmdKey | shiftKey)
  var key = "H"
  var enabled = true

  var label: String {
    guard enabled else { return "Off" }
    let keys = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
    return keys.filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + key
  }

  init() {}

  init?(event: NSEvent) {
    let flags = event.modifierFlags
    guard !flags.intersection([.command, .control, .option]).isEmpty,
      let text = event.characters(byApplyingModifiers: []), text.count == 1,
      text.first?.isLetter == true || text.first?.isNumber == true
    else { return nil }
    code = UInt32(event.keyCode)
    key = text.uppercased()
    modifiers = 0
    if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
    if flags.contains(.control) { modifiers |= UInt32(controlKey) }
    if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
    if flags.contains(.option) { modifiers |= UInt32(optionKey) }
  }

  static func stored(in defaults: UserDefaults) -> Self {
    guard let data = defaults.data(forKey: "searchShortcut"),
      let value = try? JSONDecoder().decode(Self.self, from: data)
    else { return Self() }
    return value
  }
}

@MainActor @Observable final class QuickControls {
  enum Sheet: String, Identifiable {
    case search, setup
    var id: String { rawValue }
  }
  var sheet: Sheet?
  private(set) var shortcut = SearchShortcut.stored(in: .standard)
  private(set) var shortcutError: String?
  @ObservationIgnored private var handler: EventHandlerRef?
  @ObservationIgnored private var hotKey: EventHotKeyRef?
  @ObservationIgnored var afterDismiss: (() -> Void)?

  func start(_ model: Monitor, firstLaunch: Bool? = nil) {
    guard !model.demo, !model.testing, !model.benchmark else { return }
    let defaults = UserDefaults.standard
    (AppAppearance(rawValue: defaults.string(forKey: "appearance") ?? "") ?? .system).apply()
    shortcut = SearchShortcut.stored(in: defaults)
    setShortcut(shortcut, save: false)
    let isNew =
      firstLaunch
      ?? (model.roots.isEmpty
        && !FileManager.default.fileExists(
          atPath: model.support.appendingPathComponent("history.sqlite").path)
        && ["agentMode", "transferBeta", "asked"].allSatisfy { defaults.object(forKey: $0) == nil })
    if isNew && !defaults.bool(forKey: "didFinishSetup") { sheet = .setup }
  }

  func show(_ model: Monitor) {
    model.open()
    guard sheet == nil, model.window?.attachedSheet == nil else { return }
    sheet = .search
  }

  func setup(_ model: Monitor) {
    guard !model.demo else { return }
    model.open()
    sheet = .setup
  }

  func shutdown() {
    if let hotKey { UnregisterEventHotKey(hotKey) }
    if let handler { RemoveEventHandler(handler) }
    handler = nil
    hotKey = nil
    afterDismiss = nil
  }

  // Register only the requested key combination. No input monitoring permission is needed.
  func setShortcut(_ value: SearchShortcut, save: Bool = true) {
    shortcutError = nil
    if value.enabled {
      if handler == nil {
        var type = EventTypeSpec(
          eventClass: OSType(kEventClassKeyboard),
          eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(
          GetApplicationEventTarget(),
          { _, event, _ in
            var id = EventHotKeyID()
            guard
              GetEventParameter(
                event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                nil, &id) == noErr, id.signature == 0x4857_5452, id.id == 1
            else { return OSStatus(eventNotHandledErr) }
            Task { @MainActor in
              if let model = Monitor.current, model.active { model.quick.show(model) }
            }
            return noErr
          }, 1, &type, nil, &handler)
        guard status == noErr else {
          shortcutError = "Quick search could not register a global shortcut."
          return
        }
      }
      if value == shortcut && hotKey != nil { return }
      var next: EventHotKeyRef?
      let status = RegisterEventHotKey(
        value.code, value.modifiers,
        EventHotKeyID(signature: 0x4857_5452, id: 1), GetApplicationEventTarget(), 0, &next)
      guard status == noErr, let next else {
        shortcutError = "\(value.label) is unavailable. Choose another shortcut."
        return
      }
      if let hotKey { UnregisterEventHotKey(hotKey) }
      hotKey = next
    } else if let hotKey {
      UnregisterEventHotKey(hotKey)
      self.hotKey = nil
    }
    shortcut = value
    if save {
      UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: "searchShortcut")
    }
  }
}

extension View {
  @MainActor func quickSheets(model: Monitor) -> some View {
    @Bindable var quick = model.quick
    return sheet(
      item: $quick.sheet,
      onDismiss: {
        let action = quick.afterDismiss
        quick.afterDismiss = nil
        action?()
      }
    ) { sheet in
      Group {
        switch sheet {
        case .setup: QuickSetup(model: model)
        case .search: QuickSearch(model: model)
        }
      }.foregroundStyle(Color.ink).tint(Color.current).monospacedDigit()
    }
  }
}
