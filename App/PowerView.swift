import Charts
import HighwaterCore
import PlatformKit
import SwiftUI
import TransferKit

func powerDuration(_ seconds: Double) -> String {
  Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds],
                                                        width: .narrow, maximumUnitCount: 2))
}

struct PowerView: View {
  let model: Monitor
  private var power: PowerModel { model.power }
  @State private var all = false

  var body: some View {
    if let sample = power.current, let last = power.history.last {
      HStack(alignment: .top, spacing: 14) {
        battery(sample, last: last)
        thermal(last)
      }.fixedSize(horizontal: false, vertical: true)
      activity
      if sample.reduceBackgroundWork {
        HStack {
          Label("Highwater checks optional readings less often. Critical alerts stay active.",
                systemImage: "leaf").foregroundStyle(Color.activeText)
          Spacer()
          Button("Monitoring settings") { model.open(.settings) }.buttonStyle(HWButton())
        }.panel()
      }
      events(sample)
        .onChange(of: sample.sampledAt, initial: true) { _, _ in power.checkIdle() }
      graphics
      PowerCostView(model: model)
    } else {
      ContentUnavailableView(model.demo ? "Live power readings are off in the demo" : "Waiting for power readings",
                             systemImage: "battery.75percent")
      if !power.events.isEmpty { events(nil) }
    }
  }

  private func battery(_ sample: PlatformSnapshot, last: PowerPoint) -> some View {
    let points = power.history.filter { $0.battery != nil }
    return VStack(alignment: .leading, spacing: 9) {
      HStack {
        Text("Battery").font(.headline)
        Spacer()
        Text("Low Power Mode " + (sample.lowPowerMode ? "on" : "off")).foregroundStyle(Color.muted)
          .font(.callout)
      }
      HStack(alignment: .firstTextBaseline) {
        Text(last.battery.map { "\($0)%" } ?? "—").font(.system(size: 26, weight: .semibold))
        Text(last.charging == true ? "Charging" : last.source.rawValue).foregroundStyle(Color.muted)
      }
      if points.count >= 2, let start = points.first?.battery, let end = last.battery {
        Chart(points) { point in
          LineMark(x: .value("Time", point.date), y: .value("Battery %", point.battery ?? 0),
                   series: .value("Interval", point.epoch)).foregroundStyle(Color.lagoon)
        }.chartYScale(domain: .automatic(includesZero: false)).chartYAxis(.hidden)
          .chartXAxis(.hidden).frame(height: 44)
        Text("\(end - start, format: .number.sign(strategy: .always())) percentage points across readings")
      } else {
        Text(last.battery == nil ? "Battery level unavailable" : "Waiting for another sample")
          .frame(minHeight: 44)
      }
      Text("On battery \(powerDuration(power.batterySeconds)) · Charging \(powerDuration(power.chargingSeconds))")
        .font(.callout).foregroundStyle(Color.muted)
    }.frame(maxWidth: .infinity, minHeight: 155, alignment: .topLeading).panel()
  }

  private func thermal(_ last: PowerPoint) -> some View {
    let points = power.history.filter { $0.seconds > 0 }
    let totals = Dictionary(grouping: points, by: \.thermalName)
    return VStack(alignment: .leading, spacing: 9) {
      HStack {
        Text("Thermal state").font(.headline)
        Spacer()
        Text("Last hour").foregroundStyle(Color.muted).font(.callout)
      }
      HStack(alignment: .firstTextBaseline) {
        Text(last.thermalName).font(.system(size: 26, weight: .semibold))
        Text("Now").foregroundStyle(Color.muted)
      }
      if points.isEmpty {
        Text("Waiting for another sample").frame(minHeight: 44)
      } else {
        Chart(points) { point in
          RectangleMark(
            xStart: .value("Start", point.date.addingTimeInterval(-point.seconds)),
            xEnd: .value("End", point.date), y: .value("State", "Thermal"))
            .foregroundStyle(by: .value("State", point.thermalName))
        }.chartForegroundStyleScale(["Nominal": Color.lagoon, "Fair": Color.amber,
                                    "Serious": Color.orange, "Critical": Color.red])
          .chartXScale(domain: last.date.addingTimeInterval(-3600)...last.date)
          .chartLegend(.hidden).chartYAxis(.hidden).chartXAxis(.hidden).frame(height: 44)
        Text(totals.keys.sorted().map { key in
          key + " · " + powerDuration(totals[key]?.reduce(0) { $0 + $1.seconds } ?? 0)
        }.joined(separator: "   ")).font(.callout).foregroundStyle(Color.muted)
      }
    }.frame(maxWidth: .infinity, minHeight: 155, alignment: .topLeading).panel()
  }

  private var activity: some View {
    let averages = power.activity.compactMapValues(\.average)
    let rows = power.activity.values.filter { averages[$0.id] != nil }.sorted {
      (averages[$0.id] ?? 0) > (averages[$1.id] ?? 0)
    }
    return VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text("Sustained CPU activity").font(.headline)
        Spacer()
        Text("Last hour · 100% per core").foregroundStyle(Color.muted)
      }
      if rows.isEmpty { Text("Waiting for consecutive app readings.").foregroundStyle(Color.muted) }
      else {
        HStack {
          Text("App").frame(maxWidth: .infinity, alignment: .leading)
          Text("Avg CPU ↓").frame(width: 75, alignment: .trailing)
          Text("Peak CPU").frame(width: 70, alignment: .trailing)
          Text("CPU time").frame(width: 78, alignment: .trailing)
          Text("Activity").frame(width: 88, alignment: .trailing)
        }.font(.callout).foregroundStyle(Color.muted)
        ForEach(rows.prefix(all ? rows.count : 5)) { row in
          Divider()
          HStack {
            if let app = model.workers.applications.apps.first(where: { $0.id == row.id }) {
              ApplicationIcon(app: app, side: 24)
            }
            VStack(alignment: .leading, spacing: 2) {
              Text(row.name).fontWeight(.medium).lineLimit(1)
              Text("\(powerDuration(row.measured)) measured · \(powerDuration(row.background)) background")
                .font(.caption).foregroundStyle(Color.muted).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(appCPU(row.average)).frame(width: 75, alignment: .trailing)
            Text(appCPU(row.peak)).frame(width: 70, alignment: .trailing)
            Text(powerDuration(row.cpuTime)).frame(width: 78, alignment: .trailing)
            HWSparkline(points: row.points.compactMap { point in
              point.cpu.map { Reading(point.date, Int64($0 * 100), epoch: point.epoch) }
            }, color: .current).frame(width: 88, height: 25)
          }
        }
        if rows.count > 5 {
          Button(all ? "Show fewer apps" : "Show all \(rows.count) apps") { all.toggle() }.buttonStyle(.link)
        }
        Text("Averages use observed intervals. Background means another app was in front at both readings. Missing processes can lower totals.")
          .font(.callout).foregroundStyle(Color.muted)
      }
    }.panel()
  }

  private var graphics: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack {
        Text("Graphics hardware").font(.headline)
        Spacer()
        Button(power.checkingGraphics ? "Checking…" : "Check GPUs") {
          Task { await power.checkGraphics() }
        }.buttonStyle(HWButton()).disabled(power.checkingGraphics)
      }
      if let result = power.graphics {
        if result.devices.isEmpty { Text("No Metal device available") }
        ForEach(result.devices.indices, id: \.self) { index in
          let device = result.devices[index]
          Divider()
          LabeledContent(device.name, value: device.unifiedMemory ? "Unified memory" : "Separate memory")
          if let bytes = device.recommendedWorkingSetBytes {
            LabeledContent("Recommended maximum working set", value: Measure.bytes(Int64(clamping: bytes)))
          }
        }
        HStack {
          Text(result.sampledAt, style: .time)
          Text(String(format: "· Check took %.1f ms", result.elapsedSeconds * 1000))
        }.font(.callout).foregroundStyle(Color.muted)
      }
      Text("Metal reports a recommended memory limit for good performance. Current GPU load, memory use and power draw are unavailable.")
        .font(.callout).foregroundStyle(Color.muted)
    }.panel()
  }

  private func events(_ sample: PlatformSnapshot?) -> some View {
    VStack(alignment: .leading, spacing: 9) {
      Text("Power events · Last hour").font(.headline)
      LabeledContent("Time since last session input", value: power.inputIdleSeconds.map(powerDuration) ?? "Unavailable")
      LabeledContent("Active sleep assertions", value: sample?.sleepAssertions.map {
        $0.isEmpty ? "None observed" : $0.joined(separator: ", ")
      } ?? "Unavailable")
      ForEach(power.events.reversed()) { event in
        Divider()
        HStack {
          Text(event.date, style: .time).foregroundStyle(Color.muted)
          Text(event.label)
          Spacer()
          if let app = event.overlap { Text("Most CPU · " + app).foregroundStyle(Color.muted) }
        }
      }
      Text("App activity can overlap a change. Highwater cannot measure how much energy an app used.")
        .font(.callout).foregroundStyle(Color.muted)
    }.panel()
  }
}

struct PowerCostView: View {
  let model: Monitor
  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      Text("Highwater resource use").font(.headline)
      if let sample = model.power.current {
        cost("Highwater", sample.cpuPercent, sample.footprintBytes, sample.bytesWritten,
             sample.idleWakeupsPerSecond)
      }
      if let helper = model.transfers.latest?.helperCost {
        cost("nettop", helper.cpuPercent, helper.footprintBytes, helper.bytesWritten,
             helper.idleWakeupsPerSecond)
      }
      Text("CPU and idle wakeups use the latest interval for Highwater and the lifetime average for nettop. Writes are totals since launch.")
        .font(.callout).foregroundStyle(Color.muted)
      Divider()
      LabeledContent("Process collector", value: model.workers.tickCost.map {
        String(format: "%.1f ms", $0 * 1000)
      } ?? "Unavailable")
      LabeledContent("Network helper", value: model.transfers.enabled
                     ? model.transfers.latest?.coverage.rawValue.capitalized ?? "Starting" : "Off")
    }.panel()
  }

  private func cost(_ title: String, _ cpu: Double?, _ memory: UInt64?, _ writes: UInt64?,
                    _ wakeups: Double?) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(title).fontWeight(.medium)
      Text([
        cpu.map { String(format: "%.2f%% CPU", $0) } ?? "CPU unavailable",
        appBytes(memory.map { Int64(clamping: $0) }) + " memory",
        Measure.bytes(writes.map { Int64(clamping: $0) }) + " written",
        wakeups.map { String(format: "%.2f idle wakeups/s", $0) } ?? "Wakeups unavailable"
      ].joined(separator: " · "))
    }
  }
}
