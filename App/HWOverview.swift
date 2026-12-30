import HighwaterCore
import ProcessKit
import SafetyKit
import SwiftUI

struct HWOverview: View {
  let model: Monitor
  @State private var metric = HWMetric.memory

  var body: some View {
    if let issue = model.safety.top {
      AlertCard(model: model, item: issue)
    }
    if model.safety.top?.family != "volume" {
      ViewThatFits(in: .horizontal) {
        metrics(columns: 4).frame(minWidth: 740)
        metrics(columns: 2)
      }
    }
    HWHistoryChart(model: model, metric: $metric)
      .onChange(of: model.safety.top?.family, initial: true) { old, new in
        if new == "volume" { metric = .disk } else if old == "volume" { metric = .memory }
      }
    if model.safety.top?.family == "volume" {
      HWStorageReview(model: model)
    } else {
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .top, spacing: 16) {
          HWTopApps(model: model, trends: true).frame(minWidth: 425)
          HWRecent(model: model).frame(minWidth: 320, maxWidth: 385)
        }
        HStack(alignment: .top, spacing: 14) {
          HWTopApps(model: model, trends: false).frame(minWidth: 340)
          HWRecent(model: model).frame(minWidth: 295)
        }
        VStack(spacing: 16) {
          HWTopApps(model: model, trends: true)
          HWRecent(model: model)
        }
      }
    }
    if model.roots.isEmpty {
      HStack {
        Label("Add a project to track folder changes.", systemImage: "folder")
          .foregroundStyle(Color.muted)
        Spacer()
        Button("Add project…") { model.pick() }.buttonStyle(HWButton())
      }.panel()
    }
  }
  private func metrics(columns: Int) -> some View {
    LazyVGrid(
      columns: Array(repeating: GridItem(.flexible(), spacing: 13), count: columns), spacing: 13
    ) {
      ForEach(HWMetric.allCases) { item in
        Button {
          metric = item
        } label: {
          HWStat(model: model, metric: item)
        }.buttonStyle(.plain).help("Show " + item.rawValue + " history")
      }
    }
  }

}

struct HWStat: View {
  let model: Monitor
  let metric: HWMetric
  var body: some View {
    let value = model.hwValue(metric)
    let pieces = value.replacingOccurrences(of: "%", with: " %").split(separator: " ")
    VStack(alignment: .leading, spacing: 8) {
      Label {
        Text(metric.rawValue).foregroundStyle(Color.muted)
      } icon: {
        Image(systemName: metric.icon).foregroundStyle(metric.color)
      }.font(.system(size: 13, weight: .medium))
      HStack(spacing: 8) {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
          Text(String(pieces.first ?? "—")).font(.system(size: 27, weight: .bold)).tracking(-0.9)
          if pieces.count > 1 {
            Text(String(pieces[1])).font(.system(size: 15, weight: .semibold)).foregroundStyle(
              Color.muted)
          }
        }.lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
        Spacer(minLength: 0)
        HWSparkline(points: model.hwSamples(metric), color: metric.color).frame(
          maxWidth: 80, maxHeight: 34)
      }.frame(height: 32)
      Text(model.hwDetail(metric)).foregroundStyle(Color.muted).font(.system(size: 12))
        .lineLimit(1).minimumScaleFactor(0.78)
    }.frame(maxWidth: .infinity, alignment: .leading).panel().contentShape(Rectangle())
      .accessibilityElement(children: .combine)
  }
}

struct HWSectionLink: View {
  let title: String
  let link: String
  let action: () -> Void
  var body: some View {
    HStack {
      Text(title).font(.system(size: 16, weight: .semibold)).tracking(-0.35)
      Spacer(minLength: 4)
      Button(action: action) {
        HStack(spacing: 6) {
          Text(link)
          Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
        }.font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color.current)
      }.buttonStyle(.plain)
    }.lineLimit(1)
  }
}

private struct HWTopApps: View {
  let model: Monitor
  let trends: Bool
  var body: some View {
    let apps = model.workers.applications.apps.prefix(4)
    VStack(spacing: 0) {
      HWSectionLink(title: "Top apps", link: "View activity") {
        model.workers.appSelection = nil
        model.open(.apps)
      }.padding(.horizontal, 19).frame(height: 58)
      HStack(spacing: 12) {
        Text("Application").frame(maxWidth: .infinity, alignment: .leading)
        Text("CPU").frame(width: 48, alignment: .trailing).help("100% equals one core.")
        Text("Memory ↓").frame(width: 82, alignment: .trailing)
        if trends { Text(model.range.title).frame(width: 86, alignment: .leading) }
      }.foregroundStyle(Color.muted).font(.system(size: 11.5, weight: .medium))
        .padding(.horizontal, 19).frame(height: 31).background(Color.tableHeading)
      if apps.isEmpty {
        Text(model.workers.last == nil ? "Checking running apps…" : "No running apps observed")
          .foregroundStyle(Color.muted).frame(height: 112)
      }
      ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
        Divider()
        Button {
          model.workers.appSelection = app.id
          model.open(.apps)
        } label: {
          HStack(spacing: 12) {
            ApplicationIcon(app: app, side: 25)
            Text(app.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
              .frame(maxWidth: .infinity, alignment: .leading)
            Text(appCPU(app.total.cpu)).frame(width: 48, alignment: .trailing)
            Text(appBytes(app.total.bytes)).fontWeight(.semibold).frame(
              width: 82, alignment: .trailing)
            if trends {
              let samples = model.power.activity[app.id]?.trend(\.memory) ?? []
              let demo =
                model.workers.agents.live.first { $0.session.host == app.name }?.memory ?? []
              let points = (model.demo ? demo : samples).filter { $0.date >= model.hwRangeStart }
              if points.count > 1 {
                HWSparkline(
                  points: points, color: [Color.lagoon, .hwBlue, .violet, .hwGreen][index]
                )
                .frame(width: 86, height: 27)
              } else {
                Text("—").foregroundStyle(Color.muted).frame(width: 86)
              }
            }
          }.lineLimit(1).padding(.horizontal, 19).frame(height: 46)
        }.buttonStyle(InspectRowStyle()).help(app.name + " · 100% CPU equals one core")
      }
      Spacer(minLength: 12)
    }.frame(minHeight: 283, alignment: .top).panel(0)
  }
}

struct HWEvent: Identifiable {
  let id: String
  let date: Date
  let title: String
  let detail: String
  let icon: String
  let color: Color
  let action: @MainActor () -> Void
}

extension Monitor {
  var hwEvents: [HWEvent] {
    var events = safety.records.prefix(6).map { incident in
      let card = AlertCard(model: self, item: incident)
      let resolved = incident.resolvedAt != nil
      return HWEvent(
        id: incident.id, date: incident.resolvedAt ?? incident.firstSeen,
        title: incident.markedExpected ? "Expected · " + incident.family : resolved ? "Resolved · " + incident.family : card.title,
        detail: roots.first(where: { $0.id == incident.projectID }).map(title) ?? card.detail,
        icon: resolved
          ? "checkmark.circle"
          : incident.family == "volume" ? "internaldrive" : "exclamationmark.triangle",
        color: resolved ? .hwGreen : incident.severity == .critical ? .danger : .amber,
        action: { self.showIncident(incident.id) })
    }
    for run in sessions.archive.prefix(6) {
      let action = run.end == nil ? " started" : " ended"
      events.append(
        HWEvent(
          id: run.id, date: run.end ?? run.start, title: run.label + action,
          detail: roots.first(where: { $0.id == run.project }).map(title) ?? "Tracked run",
          icon: "terminal", color: .hwBlue,
          action: {
            self.sessions.selected = run.id
            self.open(.sessions)
          }))
    }
    if let mark = safety.mark {
      events.append(
        HWEvent(
          id: "mark", date: mark.at, title: "Mark set", detail: "Compare changes since mark",
          icon: "flag", color: .violet,
          action: {
            self.range = .mark
            self.open(.storage)
          }))
    }
    return events.sorted { $0.date > $1.date }
  }
}

struct HWEventRow: View {
  let event: HWEvent
  var onOpen: () -> Void = {}
  var body: some View {
    Button {
      onOpen()
      event.action()
    } label: {
      HStack(spacing: 11) {
        Image(systemName: event.icon).foregroundStyle(event.color).frame(width: 31, height: 31)
          .background(event.color.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
        VStack(alignment: .leading, spacing: 3) {
          Text(event.title).font(.system(size: 13, weight: .semibold))
          Text(event.detail).font(.system(size: 12)).foregroundStyle(Color.muted).truncationMode(
            .middle)
        }
        Spacer(minLength: 0)
        Text(event.date, format: .dateTime.hour().minute()).font(.system(size: 11.5))
          .foregroundStyle(Color.muted).fixedSize()
      }.lineLimit(1).frame(height: 52)
    }.buttonStyle(InspectRowStyle()).help(
      event.title + "\n" + event.detail + "\n" + event.date.formatted())
  }
}

private struct HWRecent: View {
  let model: Monitor
  var body: some View {
    let events = model.hwEvents.prefix(4)
    VStack(spacing: 0) {
      HWSectionLink(title: "Recent events", link: "Timeline") {
        model.safety.selected = nil
        model.open(.incidents)
      }.frame(height: 58)
      if events.isEmpty {
        Label("No recent events", systemImage: "clock").foregroundStyle(Color.muted).frame(
          height: 138)
      }
      ForEach(events) { event in HWEventRow(event: event) }
      Spacer(minLength: 12)
    }.padding(.horizontal, 19).frame(minHeight: 283, alignment: .top).panel(0)
  }
}

private struct HWStorageReview: View {
  let model: Monitor
  var body: some View {
    let folders = model.roots.compactMap { root -> (Root, FolderDelta)? in
      guard let folder = model.folders(root).first, folder.bytes > 0 else { return nil }
      return (root, folder)
    }.sorted { $0.1.bytes > $1.1.bytes }
    VStack(spacing: 13) {
      HWSectionLink(title: "Fastest growing folders", link: "All folders") { model.open(.storage) }
      if folders.isEmpty {
        Text("No growth detected in watched folders.").foregroundStyle(Color.muted)
      }
      ForEach(folders.prefix(3), id: \.0.id) { root, folder in
        Divider()
        HStack {
          Image(systemName: "folder.fill").foregroundStyle(model.tint(root))
          Text(model.title(root) + (folder.id.isEmpty ? "" : " / " + folder.id))
            .lineLimit(1).truncationMode(.middle)
          Spacer()
          Text(Measure.bytes(folder.bytes, signed: true)).fontWeight(.semibold)
          Button("Reveal") { model.reveal(root, path: folder.id) }.disabled(model.demo)
        }
      }
      Divider()
      HStack {
        Text("Folder growth alone cannot identify the writer.").foregroundStyle(Color.muted)
        Spacer()
        Button("Review workers") { model.open(.processes) }
        Button("Reclaim") { model.open(.reclaim) }
      }
    }.buttonStyle(HWButton()).panel()
  }
}
