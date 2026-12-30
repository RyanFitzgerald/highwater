import PlatformKit
import SwiftUI

struct GeneralPreferences: View {
  let model: Monitor
  @AppStorage("menuDisplay") private var display = "health"
  @AppStorage("appearance") private var appearance = AppAppearance.system
  @AppStorage("awayMinutes") private var away = 60
  @State private var recording = false
  private let choices = [
    ("health", "Health", "heart"), ("memory", "Memory", "memorychip"), ("cpu", "CPU", "cpu"),
    ("network", "Network", "arrow.up.arrow.down"), ("agents", "Agents", "terminal"),
  ]

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      SettingsTitle(title: "Menu bar display", icon: "menubar.rectangle")
      HStack(spacing: 8) {
        ForEach(choices, id: \.0) { key, name, icon in
          let selected = key == display
          Button {
            display = key
          } label: {
            VStack(spacing: 10) {
              HStack(spacing: 5) {
                Image(model.symbol).resizable().scaledToFit().frame(width: 20, height: 17)
                if let value = model.menuReading(key) {
                  Text(value).font(.callout.weight(.medium)).lineLimit(1).minimumScaleFactor(0.7)
                }
              }.accessibilityHidden(true)
              Label(name, systemImage: icon).font(.callout.weight(.medium)).lineLimit(1)
            }.padding(.vertical, 13).frame(maxWidth: .infinity)
              .background(
                selected ? Color.selectedRow : Color.segment, in: RoundedRectangle(cornerRadius: 9)
              )
              .overlay(
                RoundedRectangle(cornerRadius: 9).strokeBorder(
                  selected ? Color.current : Color.rule)
              )
              .contentShape(Rectangle())
          }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
        }
      }
      if display == "network" && !model.transfers.enabled {
        Text("Turn on network traffic in Monitoring to see transfer rates.").foregroundStyle(
          Color.muted)
      }
    }.panel().disabled(model.demo)

    VStack(alignment: .leading, spacing: 13) {
      SettingsTitle(title: "Appearance and shortcuts", icon: "circle.lefthalf.filled")
      SettingsRow(title: "Appearance", detail: "Follow the Mac or choose a fixed appearance.") {
        Segments(options: AppAppearance.allCases.map { ($0, $0.rawValue) }, selection: $appearance)
          .onChange(of: appearance) { appearance.apply() }
      }
      Divider()
      SettingsRow(title: "Quick search", detail: "Open from any app.") {
        HStack(spacing: 10) {
          Text(model.quick.shortcut.label).font(.system(.body, design: .rounded).weight(.medium))
            .padding(.horizontal, 8).padding(.vertical, 4).background(
              Color.segment, in: RoundedRectangle(cornerRadius: 6))
          Button("Change…") { recording = true }.buttonStyle(HWButton())
        }
      }
      if let error = model.quick.shortcutError {
        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Color.amber)
      }
      Divider()
      if !model.demo {
        PlatformSettingsView(monitor: model.platform)
        Divider()
      }
      SettingsRow(title: "While you were away", detail: "Show a summary after this much time away.")
      {
        Picker("Absence interval", selection: $away) {
          Text("Off").tag(0)
          Text("15 minutes").tag(15)
          Text("30 minutes").tag(30)
          Text("1 hour").tag(60)
          Text("2 hours").tag(120)
          Text("4 hours").tag(240)
        }.labelsHidden()
      }
    }.panel().disabled(model.demo)
      .sheet(isPresented: $recording) { ShortcutEditor(quick: model.quick) }
  }
}

private struct ShortcutEditor: View {
  let quick: QuickControls
  @Environment(\.dismiss) var dismiss
  @State private var invalid = false
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      SettingsTitle(title: "Quick search shortcut", icon: "keyboard")
      Text("Press a letter or number with Command, Control or Option. You can also add Shift.")
        .fixedSize(horizontal: false, vertical: true)
      Text(invalid ? "Choose a key with a modifier." : "Press a shortcut…")
        .frame(maxWidth: .infinity).panel().background(
          ShortcutInput { event in
            if event.keyCode == 53 {
              dismiss()
              return
            }
            guard let value = SearchShortcut(event: event) else {
              invalid = true
              return
            }
            save(value)
          })
      if let error = quick.shortcutError { Text(error).foregroundStyle(Color.amber) }
      HStack {
        Button("Turn off") {
          var value = quick.shortcut
          value.enabled = false
          save(value)
        }
        Button("Use default") { save(SearchShortcut()) }
        Spacer()
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
      }.buttonStyle(HWButton())
    }.padding(22).frame(width: 408)
  }
  private func save(_ value: SearchShortcut) {
    invalid = false
    quick.setShortcut(value)
    if quick.shortcutError == nil { dismiss() }
  }
}

private struct ShortcutInput: NSViewRepresentable {
  let receive: (NSEvent) -> Void
  final class Input: NSView {
    var receive: ((NSEvent) -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      window?.makeFirstResponder(self)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      guard window?.firstResponder === self else { return false }
      receive?(event)
      return true
    }
    override func keyDown(with event: NSEvent) { receive?(event) }
  }
  func makeNSView(context: Context) -> Input { Input() }
  func updateNSView(_ view: Input, context: Context) { view.receive = receive }
}
