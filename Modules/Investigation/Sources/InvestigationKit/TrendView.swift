import SwiftUI
import Charts

extension Color {
    static let current = Color(red: 8/255, green: 117/255, blue: 245/255)
    static let aqua = Color(red: 80/255, green: 218/255, blue: 234/255)
}

struct Panel<Content: View>: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.separator, lineWidth: contrast == .increased ? 1.5 : 0.6))
    }
}

struct TrendView: View {
    let data: InvestigationData
    let resource: Resource
    let selected: InvestigationSample?
    let choose: (Date) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    private let gutter: CGFloat = 72

    private var color: Color {
        if resource == .memory { return scheme == .dark ? Color(red: 0.74, green: 0.63, blue: 1) : .indigo }
        return scheme == .dark ? .aqua : .current
    }

    private var domain: ClosedRange<Date> {
        data.start...max(data.end, data.start.addingTimeInterval(1))
    }

    private var title: String { resource == .disk ? data.diskMetric.rawValue : "Memory" }
    private var limit: Int64? { resource == .disk ? data.diskLimit : data.memoryLimit }
    private var signed: Bool { resource == .disk && data.diskMetric == .change }
    private var amount: String { quantity((selected ?? data.samples.last).flatMap(resource.value), signed: signed) }

    var body: some View {
        Panel {
            HStack(alignment: .firstTextBaseline) {
                Label {
                    Text(title)
                } icon: {
                    Image(systemName: resource == .disk ? "internaldrive" : "memorychip").foregroundStyle(color)
                }.font(.headline).foregroundStyle(.primary)
                Spacer()
                Text(amount).font(.title3.weight(.semibold)).foregroundStyle(.primary)
            }
            HStack {
                Text(resource.coverage(data)).foregroundStyle(.secondary)
                Spacer()
                if let limit {
                    Label("\(quantity(limit)) \(data.diskMetric == .available && resource == .disk ? "reserve" : "budget")",
                          systemImage: "minus").foregroundStyle(.primary)
                }
            }.font(.callout)
            GeometryReader { proxy in
                let trend = Trend(data: data, resource: resource, limit: limit, width: proxy.size.width - gutter)
                HStack(spacing: 0) {
                    VStack(alignment: .trailing, spacing: 0) {
                        ForEach(trend.ticks.reversed(), id: \.self) { tick in
                            if tick < trend.domain.upperBound { Spacer(minLength: 0) }
                            Text(quantity(Int64(exactly: tick) ?? (tick < 0 ? .min : .max))).lineLimit(1).minimumScaleFactor(0.75)
                        }
                    }
                    .padding(.vertical, -7)
                    .padding(.trailing, 10)
                    .frame(width: gutter, alignment: .trailing)
                    chart(trend)
                }
            }
            .frame(height: 123)
            .padding(.vertical, 7)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title), \(amount). \(resource.coverage(data))")
            .accessibilityHint("Use the previous and next reading buttons to review both charts.")
            GeometryReader { metrics in
                let elapsed = data.end.timeIntervalSince(data.start)
                let divisions = elapsed < 1 ? 1 : (metrics.size.width > 430 ? 4 : 2)
                ForEach(0...divisions, id: \.self) { tick in
                    let offset = elapsed * Double(tick) / Double(divisions)
                    let fraction = CGFloat(tick) / CGFloat(divisions)
                    let anchor: Alignment = tick == 0 ? .leading : (tick == divisions ? .trailing : .center)
                    let width = min(104, metrics.size.width / CGFloat(divisions + 1))
                    if tick == 0 || elapsed >= 1 {
                        Text(timeLabel(data.start.addingTimeInterval(offset))).lineLimit(1)
                            .minimumScaleFactor(0.8).frame(width: width, alignment: anchor)
                            .position(x: max(width / 2, min(metrics.size.width - width / 2, metrics.size.width * fraction)), y: 7)
                    }
                }
            }.frame(height: 14).padding(.leading, gutter)
        }
        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
    }

    private func timeLabel(_ date: Date) -> String {
        switch data.end.timeIntervalSince(data.start) {
        case ..<240: date.formatted(date: .omitted, time: .standard)
        case 86400...: date.formatted(.dateTime.month(.abbreviated).day().hour())
        default: date.formatted(date: .omitted, time: .shortened)
        }
    }

    private func chart(_ trend: Trend) -> some View {
        Chart {
            ForEach(trend.ticks, id: \.self) { tick in
                RuleMark(y: .value("Level", tick))
                    .lineStyle(StrokeStyle(lineWidth: 0.8, dash: [3, 3])).foregroundStyle(.secondary.opacity(0.28))
            }
            if let limit {
                RuleMark(y: .value("Threshold", Double(limit)))
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 4])).foregroundStyle(.orange)
            }
            ForEach(trend.points) { point in
                if !signed {
                    AreaMark(x: .value("Time", point.time), y: .value(title, Double(point.bytes)),
                             series: .value("Segment", point.segment), stacking: .unstacked)
                        .foregroundStyle(LinearGradient(colors: [color.opacity(0.22), color.opacity(0.01)],
                                                       startPoint: .top, endPoint: .bottom))
                }
                LineMark(x: .value("Time", point.time), y: .value(title, Double(point.bytes)),
                         series: .value("Segment", point.segment))
                    .foregroundStyle(color)
                    .lineStyle(StrokeStyle(lineWidth: contrast == .increased ? 3 : 2, lineJoin: .round))
                if trend.isolated.contains(point.id) || (selected == nil && point.id == data.samples.last?.id) {
                    PointMark(x: .value("Time", point.time), y: .value(title, Double(point.bytes)))
                        .foregroundStyle(color).symbolSize(22)
                }
            }
            if let selected {
                RuleMark(x: .value("Selection", selected.time)).foregroundStyle(.primary.opacity(0.65))
                if let bytes = resource.value(selected) {
                    PointMark(x: .value("Time", selected.time), y: .value(title, Double(bytes)))
                        .foregroundStyle(color).symbolSize(60)
                }
            }
        }
        .chartXScale(domain: domain, range: .plotDimension(startPadding: 0, endPadding: 0))
        .chartYScale(domain: trend.domain, range: .plotDimension(startPadding: 0, endPadding: 0))
        .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
        .overlay {
            if trend.points.isEmpty { Text("No measurements in this interval").font(.callout) }
            GeometryReader { proxy in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                        let fraction = min(1, max(0, drag.location.x / max(1, proxy.size.width)))
                        choose(data.start.addingTimeInterval(fraction * data.end.timeIntervalSince(data.start)))
                    })
            }
        }
    }
}
