import Charts
import HighwaterCore
import InvestigationKit
import SwiftUI

extension Color {
  static let ink = adaptive(0x141d30, 0xf4f6fb)
  static let muted = Color("HWMuted")
  static let activeText = Color("HWActiveText")
  static let selectedRow = adaptive(0xcde2ff, 0x214573)
  static let tableHeading = adaptive(0xf5f7fa, 0x22262f)
  static let segment = adaptive(0xeef2f7, 0x20252e)
  static let control = adaptive(0xffffff, 0x2b323d)
  static let amber = adaptive(0xac5504, 0xffbe60)
  static let danger = adaptive(0xbb2534, 0xff8087)
  static let warningSurface = adaptive(0xfff5e3, 0x403427)
  static let criticalSurface = adaptive(0xffedec, 0x402733)
  static let lagoon = adaptive(0x008397, 0x40d7ea)
  static let violet = adaptive(0x7456dc, 0xaf96ff)
  private static func adaptive(_ light: Int, _ dark: Int) -> Color {
    Color(
      nsColor: NSColor(name: nil) { traits in
        let rgb = traits.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        return NSColor(
          srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
          blue: CGFloat(rgb & 255) / 255, alpha: 1)
      })
  }
  static let current = adaptive(0x0069dd, 0x6bb5ff)
  static let hwBlue = adaptive(0x0875f5, 0x4d9fff)
  static let hwGreen = adaptive(0x007d59, 0x4bddaa)
  static let hwBackground = adaptive(0xf6f8fc, 0x101319)
  static let hwSidebar = adaptive(0xe8edf6, 0x191e27)
  static let hwMenu = adaptive(0xfdfdff, 0x1e232e)
  static let hwButton = adaptive(0xffffff, 0x262c36)
  static let sheet = adaptive(0xffffff, 0x191d25)
  static let rule = Color("HWRule")
}
extension View {
  func panel(_ pad: CGFloat = 16) -> some View {
    padding(pad).background(Color.sheet).clipShape(RoundedRectangle(cornerRadius: 14))
      .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.rule, lineWidth: 1)).shadow(
        color: Color.black.opacity(0.025), radius: 2, y: 1)
  }
}
struct FolderName: View {
  let model: Monitor
  let root: Root
  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: root.shared ? "shippingbox" : "folder.fill").foregroundStyle(
        model.tint(root)
      ).font(.system(size: 15)).frame(width: 18).opacity(root.shared ? 1 : 0.82)
      Text(model.title(root)).font(.system(size: 13.5, weight: .medium)).foregroundStyle(Color.ink)
        .lineLimit(1).truncationMode(.middle)
    }.help(root.path)
  }
}
extension Monitor {
  func tint(_ root: Root) -> Color {
    if root.shared { return .secondary }
    return [Color.current, Color.lagoon, Color.violet, .orange, .pink][
      (roots.firstIndex(of: root) ?? 0) % 5]
  }
  func deltaColor(_ root: Root) -> Color {
    guard (delta(root) ?? 0) > 0, let item = safety.top,
      item.family == "volume" || item.family == "growth",
      root.id == ranked.first?.id
    else { return .ink }
    return item.severity == .critical ? .danger : .amber
  }
  var ranked: [Root] { roots.sorted { (delta($0) ?? .min) > (delta($1) ?? .min) } }
}
struct IntervalControl: View {
  @Bindable var model: Monitor
  var body: some View {
    HStack(spacing: 1) {
      ForEach(Horizon.allCases, id: \.self) { option in
        let selected = model.range == option
        Button {
          model.range = option
        } label: {
          Text(option.rawValue).font(.system(size: 12, weight: selected ? .semibold : .medium))
            .foregroundStyle(selected ? Color.ink : Color.muted)
            .lineLimit(1).fixedSize(horizontal: true, vertical: false).frame(
              minWidth: option == .mark ? 82 : 0, maxWidth: .infinity, minHeight: 23
            )
            .background(selected ? Color.control : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
              RoundedRectangle(cornerRadius: 6).strokeBorder(
                selected ? Color.muted.opacity(0.22) : .clear)
            )
            .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(option == .mark && model.safety.mark == nil)
          .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }.padding(3).background(Color.segment, in: RoundedRectangle(cornerRadius: 8))

  }
}

struct Trend: View {
  let points: [Reading]
  var color = Color.current
  var compact = false
  var body: some View {
    if points.count < 2 {
      if !compact {
        Text("Waiting for a second reading").foregroundStyle(Color.muted).frame(
          maxWidth: .infinity, minHeight: 90)
      }
    } else {
      let floor = Double(points.map(\.bytes).min() ?? 0) / 1_073_741_824
      Chart(points) { point in
        if compact {
          AreaMark(
            x: .value("Time", point.date), yStart: .value("Low", floor),
            yEnd: .value("High", Double(point.bytes) / 1_073_741_824),
            series: .value("Interval", point.epoch)
          )
          .interpolationMethod(.monotone)
          .foregroundStyle(
            LinearGradient(
              colors: [color.opacity(0.24), color.opacity(0.015)], startPoint: .top,
              endPoint: .bottom))
        }
        LineMark(
          x: .value("Time", point.date),
          y: .value("Allocation", Double(point.bytes) / 1_073_741_824),
          series: .value("Interval", point.epoch)
        )
        .interpolationMethod(.monotone).foregroundStyle(color).lineStyle(
          StrokeStyle(lineWidth: compact ? 1.35 : 1.7))
      }.chartYScale(domain: .automatic(includesZero: false))
        .chartXAxis(compact ? .hidden : .automatic).chartYAxis(compact ? .hidden : .automatic)
        .frame(height: compact ? 32 : 135)
    }
  }
}

struct Stat: View {
  let name: String, symbol: String, value: String, detail: String
  var color = Color.current
  var points = [Reading]()
  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack {
        Image(systemName: symbol).foregroundStyle(color).frame(width: 16, height: 16)
        Text(name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color.muted)
      }
      HStack {
        let parts =
          value.first?.isNumber == true || value.hasPrefix("+") || value.hasPrefix("−")
          ? value.split(separator: " ") : [value[...]]
        HStack(alignment: .firstTextBaseline, spacing: 3) {
          Text(parts.first.map(String.init) ?? value).font(
            .system(size: value.count > 12 ? 16 : 26, weight: .semibold)
          ).fixedSize(horizontal: value.count < 10, vertical: false)
          if parts.count > 1 { Text(String(parts[1])).font(.system(size: 15, weight: .medium)) }
        }.lineLimit(1).minimumScaleFactor(0.8).layoutPriority(1)
        Spacer()
        if !points.isEmpty {
          Trend(points: points, color: color, compact: true).frame(maxWidth: 88)
        }
      }.frame(height: 32)
      Text(detail).foregroundStyle(Color.muted).font(.system(size: 12)).lineLimit(1)
        .minimumScaleFactor(0.8)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct HWButton: ButtonStyle {
  var primary = false
  @Environment(\.isEnabled) private var enabled
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.font(.system(size: 12.5, weight: .medium)).foregroundStyle(
      primary ? Color.white : Color.ink
    )
    .padding(.horizontal, 11).frame(height: 30)
    .background(
      primary
        ? Color(red: 0.03, green: 0.46, blue: 0.96)
        : Color.hwButton,
      in: RoundedRectangle(cornerRadius: 7)
    )
    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.12)))
    .shadow(color: .black.opacity(0.07), radius: 1, y: 1).opacity(
      enabled ? (configuration.isPressed ? 0.7 : 1) : 0.55)
  }
}

extension Horizon {
  var title: String {
    switch self {
    case .recent: "Last 5 min"
    case .hour: "Last hour"
    case .mark: "Since mark"
    }
  }
}

struct HWRange: View {
  @Bindable var model: Monitor
  var body: some View {
    Menu {
      ForEach(Horizon.allCases, id: \.self) { option in
        Button {
          model.range = option
        } label: {
          if model.range == option {
            Label(option.title, systemImage: "checkmark")
          } else {
            Text(option.title)
          }
        }.disabled(option == .mark && model.safety.mark == nil)
      }
    } label: {
      HStack(spacing: 10) {
        Text(model.range.title).font(.system(size: 12.5, weight: .medium))
        Image(systemName: "chevron.down").font(.system(size: 9))
      }.padding(.horizontal, 12).frame(height: 30)
        .background(Color.hwButton, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.ink.opacity(0.12)))
    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel("Time range").accessibilityValue(model.range.title)
  }
}
