import Charts
import HighwaterCore
import ProcessKit
import SwiftUI

// Drawing the small multiples in a single pass avoids constructing a Chart per menu row.
struct HWSparkline: View {
  let points: [Reading]
  let color: Color
  var body: some View {
    Canvas { context, size in
      guard let first = points.first, let last = points.last, last.date > first.date else { return }
      let span = last.date.timeIntervalSince(first.date)
      let minimum = Double(points.map(\.bytes).min() ?? 0)
      let maximum = Double(points.map(\.bytes).max() ?? 0)
      let gradient = GraphicsContext.Shading.linearGradient(
        Gradient(colors: [color.opacity(0.33), color.opacity(0.01)]),
        startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height))
      var line = Path()
      var start: CGFloat = 0
      var end: CGFloat = 0
      for index in points.indices {
        let point = points[index]
        let x = size.width * point.date.timeIntervalSince(first.date) / span
        let fraction =
          maximum > minimum ? (Double(point.bytes) - minimum) / (maximum - minimum) : 0.5
        let position = CGPoint(x: x, y: size.height * (0.77 - 0.66 * fraction))
        if line.isEmpty {
          line.move(to: position)
          start = x
        } else {
          line.addLine(to: position)
        }
        end = x
        if index == points.count - 1 || points[index + 1].epoch != point.epoch {
          var area = line
          area.addLine(to: CGPoint(x: end, y: size.height))
          area.addLine(to: CGPoint(x: start, y: size.height))
          area.closeSubpath()
          context.fill(area, with: gradient)
          context.stroke(
            line, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
          line = Path()
        }
      }
    }.accessibilityHidden(true)
  }
}

private struct HWTrace: Identifiable {
  let id: String
  let color: Color
  let points: [Reading]
}

struct HWHistoryChart: View {
  let model: Monitor
  @Binding var metric: HWMetric
  @State private var selection: Date?
  @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate

  private var traces: [HWTrace] {
    let readings = model.hwSamples(metric)
    let title =
      switch metric {
      case .memory: "Total used"
      case .cpu: "System total"
      case .network: "Sent and received"
      case .disk: "Space available"
      }
    let warning = metric == .disk && model.safety.top?.family == "volume"
    var result = [HWTrace(id: title, color: warning ? .danger : metric.color, points: readings)]
    if metric == .memory {
      let start = model.hwRangeStart
      let apps: [Reading]
      let agents: [Reading]
      if model.demo {
        let appBytes = ResourceTotal(model.workers.applications.apps.flatMap(\.members)).bytes ?? 0
        let agentBytes =
          ResourceTotal(model.workers.applications.agents.flatMap(\.members)).bytes ?? 0
        let base = max(1, model.workers.memory.samples.last?.bytes ?? 1)
        func scaled(_ bytes: Int64) -> [Reading] {
          model.workers.memory.samples.map {
            Reading(
              $0.date, Int64(Double(bytes) * Double($0.bytes) / Double(base)), epoch: $0.epoch)
          }
        }
        apps = scaled(appBytes)
        agents = scaled(agentBytes)
      } else {
        apps = model.dashboard.apps.samples
        agents = model.dashboard.agents.samples
      }
      result.append(HWTrace(id: "Apps", color: .hwBlue, points: apps.filter { $0.date >= start }))
      result.append(
        HWTrace(id: "Agents in apps", color: .violet, points: agents.filter { $0.date >= start }))
    }
    return result
  }

  var body: some View {
    let data = traces
    let points = data.first?.points ?? []
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Text(metric == .disk ? "Space available" : metric.rawValue + " use")
          .font(.system(size: 16, weight: .semibold))
        Spacer()
        let options: [HWMetric] =
          metric == .disk || model.safety.top?.family == "volume"
          ? [.disk, .memory, .cpu, .network] : [.memory, .cpu, .network]
        Segments(options: options.map { ($0, $0.rawValue) }, selection: $metric)
      }
      HStack(spacing: 17) {
        ForEach(data) { trace in
          HStack(spacing: 6) {
            Circle().fill(trace.color).frame(width: 7, height: 7)
            Text(trace.id)
          }
        }
        if metric == .memory {
          Image(systemName: "info.circle")
            .help("App memory includes agents. These values overlap and must not be added.")
            .accessibilityLabel("App memory includes agents.")
        }
      }.font(.system(size: 12, weight: .medium)).foregroundStyle(Color.muted)
      Group {
        if points.count >= 2 {
          plot(data, primary: points)
        } else {
          VStack(spacing: 10) {
            Image(systemName: metric.icon).font(.title2).foregroundStyle(metric.color)
            if metric == .network && !model.transfers.enabled {
              Button("Review traffic monitoring") { model.open(.network) }.buttonStyle(.link)
            } else {
              Text("Waiting for more readings").foregroundStyle(Color.muted)
            }
          }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }.frame(height: 168)
    }.padding(.horizontal, 4).panel()
      .onChange(of: metric) { selection = nil }
  }

  private func plot(_ data: [HWTrace], primary: [Reading]) -> some View {
    let peak = primary.max { $0.bytes < $1.bytes }
    let focus =
      selection.flatMap { date in
        primary.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
      } ?? peak
    let maximum = data.flatMap(\.points).map(\.bytes).max() ?? 0
    let top = max(
      1, metric == .cpu ? 10000 : metric == .memory ? max(model.hwInstalled, maximum) : maximum)
    return Chart {
      ForEach(data) { trace in
        ForEach(trace.points) { point in
          let group = trace.id + String(point.epoch)
          AreaMark(
            x: .value("Time", point.date), y: .value(trace.id, Double(point.bytes)),
            series: .value("Interval", group), stacking: .unstacked
          )
          .foregroundStyle(
            LinearGradient(
              colors: [trace.color.opacity(0.38), trace.color.opacity(0.025)],
              startPoint: .top, endPoint: .bottom)
          )
          .accessibilityHidden(true)
          LineMark(
            x: .value("Time", point.date), y: .value(trace.id, Double(point.bytes)),
            series: .value("Interval", group)
          )
          .foregroundStyle(trace.color)
          .lineStyle(
            StrokeStyle(
              lineWidth: 1.7, dash: differentiate && trace.id == "Agents in apps" ? [4, 3] : [])
          )
          .accessibilityLabel(
            trace.id + " at " + point.date.formatted(date: .omitted, time: .shortened)
          )
          .accessibilityValue(metric.format(point.bytes))
          if point.date == trace.points.last?.date || point.date == focus?.date {
            PointMark(x: .value("Time", point.date), y: .value(trace.id, Double(point.bytes)))
              .foregroundStyle(trace.color).symbolSize(35)
          }
        }
      }
      if let focus {
        RuleMark(x: .value("Time", focus.date)).lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
          .foregroundStyle(Color.muted.opacity(0.75))
          .annotation(
            position: .overlay, alignment: .top,
            overflowResolution: .init(x: .fit(to: .plot), y: .disabled)
          ) {
            VStack(alignment: .leading, spacing: 4) {
              HStack(spacing: 16) {
                Text(focus.date.formatted(date: .omitted, time: .shortened)).fontWeight(.semibold)
                if focus == peak { Text("Peak").foregroundStyle(Color.muted) }
              }.font(.caption)
              HStack(spacing: 7) {
                Circle().fill(data[0].color).frame(width: 7, height: 7)
                Text(metric.format(focus.bytes)).font(.system(size: 17, weight: .bold))
              }
            }.fixedSize().padding(10).background(Color.hwMenu, in: RoundedRectangle(cornerRadius: 10))
              .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.rule))
              .shadow(color: Color.black.opacity(0.12), radius: 6, y: 3).allowsHitTesting(false)
          }
      }
    }.chartLegend(.hidden)
      .chartYScale(domain: 0...Double(top))
      .chartYAxis {
        AxisMarks(position: .leading, values: (0...4).map { Double(top) * Double($0) / 4 }) {
          value in
          AxisGridLine(stroke: StrokeStyle(lineWidth: 0.7, dash: [3, 4]))
          AxisValueLabel {
            if let raw = value.as(Double.self) {
              Text(raw == 0 ? "0" : metric.format(Int64(raw))).foregroundStyle(Color.muted)
            }
          }
        }
      }
      .chartXAxis {
        AxisMarks(values: .automatic(desiredCount: 5)) {
          AxisValueLabel(format: .dateTime.hour().minute(), centered: false, collisionResolution: .greedy, horizontalSpacing: 4).foregroundStyle(Color.muted)
        }
      }
      .chartOverlay { proxy in
        GeometryReader { geo in
          Rectangle().fill(.clear).contentShape(Rectangle())
            .onContinuousHover { phase in
              guard case .active(let location) = phase, let frame = proxy.plotFrame,
                geo[frame].contains(location)
              else {
                selection = nil
                return
              }
              selection = proxy.value(atX: location.x - geo[frame].minX)
            }
        }
      }
  }
}
