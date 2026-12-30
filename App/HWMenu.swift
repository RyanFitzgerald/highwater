import HighwaterCore
import ProcessKit
import SafetyKit
import SwiftUI

struct Popover: View {
  let model: Monitor
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(spacing: 15) {
      HStack {
        HWBrand(size: 20)
        if model.demo { Text("Demo").font(.caption).foregroundStyle(Color.muted) }
        Spacer()
        HWHealth(model: model)
      }.padding(.bottom, 3)
      if let issue = model.safety.top { alert(issue) }
      if model.agentAccess.pending != nil {
        Button("Review agent request…") { open(.settings) }.buttonStyle(HWButton())
      }
      VStack(spacing: 0) {
        ForEach(HWMetric.allCases) { metric in
          if metric != .cpu { Divider().padding(.horizontal, 14) }
          metricRow(metric)
        }
      }.background(Color.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.ink.opacity(0.10)))
      activeWork
      if let event = model.hwEvents.first {
        Divider()
        HWEventRow(event: event) { dismiss() }.padding(.horizontal, 4)
      }
      actions
    }.monospacedDigit().foregroundStyle(Color.ink).tint(Color.current)
      .padding(18).frame(width: 400).background(Color.hwMenu)
  }

  private func open(_ page: Page) {
    dismiss()
    model.open(page)
  }

  private func incident(_ issue: Incident) {
    dismiss()
    model.showIncident(issue.id)
  }

  private func alert(_ issue: Incident) -> some View {
    let card = AlertCard(model: model, item: issue)
    let critical = issue.severity == .critical
    let color: Color = critical ? .danger : .amber
    return Button {
      incident(issue)
    } label: {
      HStack(spacing: 11) {
        Image(systemName: critical ? "exclamationmark.circle" : "exclamationmark.triangle")
          .font(.system(size: 19)).foregroundStyle(color)
        VStack(alignment: .leading, spacing: 5) {
          Text(card.title).fontWeight(.semibold).lineLimit(2)
          Text(card.detail).font(.system(size: 12)).foregroundStyle(Color.muted)
            .lineLimit(2).truncationMode(.middle)
        }
        Spacer(minLength: 0)
      }.padding(13).frame(minHeight: 64).background(
        color.opacity(0.07), in: RoundedRectangle(cornerRadius: 13)
      )
      .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(color.opacity(0.23)))
    }.buttonStyle(.plain).help("View incident")
  }

  private func metricRow(_ metric: HWMetric) -> some View {
    let affected = metric == .disk && model.safety.top?.family == "volume"
    let tint: Color =
      affected ? (model.safety.top?.severity == .critical ? .danger : .amber) : metric.color
    return Button {
      open(metric.page)
    } label: {
      HStack(spacing: 9) {
        Image(systemName: metric.icon).frame(width: 17).foregroundStyle(tint)
        Text(metric.rawValue).fontWeight(.medium)
        Spacer(minLength: 1)
        HWSparkline(points: model.hwSamples(metric), color: tint).frame(width: 96, height: 28)
        Text(model.hwValue(metric)).font(.system(size: 13, weight: .bold)).frame(
          width: 93, alignment: .trailing)
      }.lineLimit(1).padding(.horizontal, 14).frame(height: 44)
    }.buttonStyle(InspectRowStyle()).help(model.hwDetail(metric))
  }

  private var activeWork: some View {
    let rows = model.workers.applications.agents.prefix(3)
    return VStack(spacing: 0) {
      HWSectionLink(title: "Active work", link: "Sessions") {
        dismiss()
        model.showAgent(nil)
      }.padding(.top, 7).padding(.bottom, 8)
      ForEach(rows) { agent in
        let matches = model.workers.agents.live.filter { $0.session.name == agent.name }
        Button {
          dismiss()
          model.showAgent(matches.count == 1 ? matches.first?.id : nil)
        } label: {
          HStack(spacing: 10) {
            ApplicationIcon(app: agent, side: 22)
            Text(agent.name).fontWeight(.medium)
            Text(
              matches.isEmpty
                ? "· \(agent.members.count) processes"
                : "· \(matches.count) " + (matches.count == 1 ? "session" : "sessions")
            )
            .foregroundStyle(Color.muted)
            Spacer()
            Text(appBytes(agent.total.bytes)).fontWeight(.semibold)
          }.lineLimit(1).padding(.horizontal, 4).frame(height: 38)
        }.buttonStyle(InspectRowStyle())
        if agent.id != rows.last?.id { Divider() }
      }
      if rows.isEmpty {
        HStack {
          Text("No active agents").foregroundStyle(Color.muted)
          Spacer()
          Button("View apps") { open(.apps) }.buttonStyle(.link)
        }.frame(height: 32)
      }
    }
  }

  private var actions: some View {
    HStack(spacing: 10) {
      Button {
        if let issue = model.safety.top {
          incident(issue)
        } else {
          dismiss()
          model.open()
        }
      } label: {
        if model.safety.top != nil {
          Label("View incident", systemImage: "waveform.path.ecg")
        } else {
          Label("Open Highwater", systemImage: "sidebar.left")
        }
      }.buttonStyle(HWButton(primary: true)).keyboardShortcut("o")
      Spacer(minLength: 0)
      MarkButton(model: model).buttonStyle(HWButton())
      Menu {
        Button("Settings…") { open(.settings) }.keyboardShortcut(",")
        Button("Add project…") {
          dismiss()
          model.pick()
        }.disabled(model.demo)
        Menu("Time range") {
          ForEach(Horizon.allCases, id: \.self) { range in
            Button(range.title) { model.range = range }
              .disabled(range == .mark && model.safety.mark == nil)
          }
        }
        Divider()
        Button("Quit Highwater") { NSApp.terminate(nil) }.keyboardShortcut("q")
      } label: {
        Image(systemName: "gearshape").font(.system(size: 15)).frame(width: 22, height: 27)
      }.menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .accessibilityLabel("Settings and actions").help("Settings and actions")
    }
  }
}
