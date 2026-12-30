import HighwaterCore
import SafetyKit
import SwiftUI

struct DetectionSettings: View {
  let model: Monitor
  @State private var project: String?

  private func binding(_ rule: DetectionRule) -> Binding<Bool> {
    Binding {
      model.detection.preferences.enabled(rule, project: project)
        && (rule != .cpu || model.workers.cpuAlerts)
    } set: { value in
      if rule == .cpu, project == nil || value {
        model.workers.cpuAlerts = value
        if !model.testing { UserDefaults.standard.set(value, forKey: "cpuAlerts") }
      }
      if let project {
        model.detection.preferences.overrides[project, default: [:]][rule.rawValue] = value
      } else if value {
        model.detection.preferences.disabled.remove(rule)
      } else {
        model.detection.preferences.disabled.insert(rule)
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        SettingsTitle(title: "Detection rules", icon: "bell.badge")
        Spacer()
        Picker("Scope", selection: $project) {
          Text("All projects").tag(String?.none)
          ForEach(model.roots.filter { !$0.shared }) { root in
            Text(model.title(root)).tag(Optional(root.id))
          }
        }.labelsHidden().fixedSize()
      }
      Text(
        "Choose which warnings to send. The timeline keeps measured events. Project settings take priority."
      )
      .foregroundStyle(Color.muted)
      ForEach(DetectionRule.allCases, id: \.self) { rule in
        if rule != .thermal || project == nil {
          Divider()
          SettingsRow(title: rule.rawValue, detail: rule.detail) {
            Toggle(rule.rawValue, isOn: binding(rule)).labelsHidden()
          }
        }
      }
      Divider()
      HStack {
        if let until = model.detection.preferences.snooze, until > model.clock {
          Text("Snoozed until " + until.formatted(date: .omitted, time: .shortened))
          Button("Resume") { model.detection.preferences.snooze = nil }
        } else {
          Menu("Snooze warnings") {
            ForEach([15, 30, 60], id: \.self) { minutes in
              Button("\(minutes) min") {
                model.detection.preferences.snooze = model.clock.addingTimeInterval(
                  Double(minutes * 60))
              }
            }
          }.fixedSize()
        }
        Spacer()
        if let project {
          Button("Use global settings") { model.detection.preferences.overrides[project] = nil }
        }
      }
      if let item = model.safety.active.first(where: {
        (project == nil || $0.projectID == project) && DetectionRule(rawValue: $0.family) != nil
      }), let rule = DetectionRule(rawValue: item.family) {
        Divider()
        Label(item.family, systemImage: "exclamationmark.triangle").font(.headline)
        Text((item.measured.map(String.init) ?? "—") + " " + rule.unit + " · " + rule.detail)
        Text(rule.advice).foregroundStyle(Color.muted)
        Button("Inspect timeline") { model.showIncident(item.id) }
      }
    }.toggleStyle(.switch).controlSize(.small).panel()
  }
}
