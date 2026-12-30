import SwiftUI

struct NotificationPreferences {
  private let defaults: UserDefaults
  init(defaults: UserDefaults = .standard) { self.defaults = defaults }
  var privateAlerts: Bool { defaults.object(forKey: "privateAlerts") as? Bool ?? true }
  var recoveries: Bool { defaults.bool(forKey: "recoveryNotices") }
  func isQuiet(at date: Date, calendar: Calendar = .current) -> Bool {
    guard defaults.bool(forKey: "quietHours") else { return false }
    let start = defaults.object(forKey: "quietStart") as? Int ?? 22 * 60
    let end = defaults.object(forKey: "quietEnd") as? Int ?? 7 * 60
    let minute =
      calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
    return start < end ? (start..<end).contains(minute) : minute >= start || minute < end
  }
}

struct NotificationSettings: View {
  @AppStorage("privateAlerts") private var hidden = true
  @AppStorage("recoveryNotices") private var recoveries = false
  @AppStorage("quietHours") private var quiet = false
  @AppStorage("quietStart") private var start = 22 * 60
  @AppStorage("quietEnd") private var end = 7 * 60

  // Use a fixed day without a time change. Store local minutes, independent of the time zone.
  private func time(_ minutes: Binding<Int>) -> Binding<Date> {
    Binding(
      get: { Date(timeIntervalSinceReferenceDate: Double(minutes.wrappedValue * 60)) },
      set: { minutes.wrappedValue = Int($0.timeIntervalSinceReferenceDate / 60) % 1440 })
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      SettingsTitle(title: "Notification delivery", icon: "bell.badge")
      SettingsRow(
        title: "Hide details",
        detail: "Keep measurements private in banners and on the Lock Screen."
      ) {
        Toggle("Hide details", isOn: $hidden).labelsHidden()
      }
      Divider()
      SettingsRow(title: "Recovery notices", detail: "Notify me when an incident clears.") {
        Toggle("Recovery notices", isOn: $recoveries).labelsHidden()
      }
      Divider()
      SettingsRow(
        title: "Quiet hours",
        detail: "Only critical notifications can interrupt you during quiet hours."
      ) {
        Toggle("Quiet hours", isOn: $quiet).labelsHidden()
      }
      if quiet {
        HStack {
          DatePicker("From", selection: time($start), displayedComponents: .hourAndMinute)
          DatePicker("To", selection: time($end), displayedComponents: .hourAndMinute)
          if start == end { Text("All day") } else if start > end { Text("Next day") }
        }.environment(\.timeZone, .gmt)
      }
    }.toggleStyle(.switch).controlSize(.small).panel()
  }
}
