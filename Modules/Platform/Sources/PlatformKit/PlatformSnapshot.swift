import CoreGraphics
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import PlatformBridge

public struct PlatformSnapshot: Sendable, Equatable {
    public enum Power: String, Sendable {
        case battery = "Battery"
        case ac = "AC power"
        case ups = "UPS"
        case unknown = "Unavailable"
    }

    public let sampledAt: Date?
    public let footprintBytes: UInt64?
    public internal(set) var cpuPercent: Double?
    public let power: Power
    public let lowPowerMode: Bool
    public let thermalState: ProcessInfo.ThermalState

    public internal(set) var batteryPercent: Int?
    public internal(set) var charging: Bool?
    public internal(set) var systemCPUPercent: Double?
    public internal(set) var memoryBytes: Int64?
    public internal(set) var idleWakeupsPerSecond: Double?
    public internal(set) var bytesWritten: UInt64?
    public internal(set) var interval: TimeInterval?
    public internal(set) var sleepAssertions: [String]?

    /// Called only while the Power view is visible. No input events are captured.
    public static func sessionIdleSeconds() -> TimeInterval? {
        // The SDK defines kCGAnyInputEventType as (CGEventType)(~0).
        guard let anyInput = CGEventType(rawValue: UInt32.max) else { return nil }
        let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        return validIdleSeconds(seconds, uptime: ProcessInfo.processInfo.systemUptime)
    }

    static func validIdleSeconds(_ seconds: Double, uptime: Double) -> Double? {
        seconds.isFinite && seconds >= 0 && seconds <= uptime ? seconds : nil
    }

    public var onBattery: Bool? {
        switch power {
        case .battery: true
        case .ac, .ups: false
        case .unknown: nil
        }
    }

    public var reduceBackgroundWork: Bool {
        lowPowerMode || power == .battery || power == .ups || thermalState != .nominal
    }

    static let empty = PlatformSnapshot(sampledAt: nil, footprintBytes: nil, cpuPercent: nil,
                                         power: .unknown, lowPowerMode: false, thermalState: .nominal)
}

struct SystemReading: Sendable {
    let date: Date
    let uptime: TimeInterval
    let cpuSeconds: Double?
    let footprint: UInt64?
    let power: PlatformSnapshot.Power
    let lowPowerMode: Bool
    let thermalState: ProcessInfo.ThermalState

    var batteryPercent: Int?
    var charging: Bool?
    var ticks: highwater_ticks?
    var memoryBytes: Int64?
    var wakeups: UInt64?
    var written: UInt64?
    var assertions: [String]?

    static func read() -> Self {
        let process = ProcessInfo.processInfo
        var cost = highwater_cost()
        let measured = highwater_self_cost(&cost)
        var ticks = highwater_ticks()
        var used: Int64 = 0
        let power = readPower()
        var usage = rusage()
        let cpu = getrusage(RUSAGE_SELF, &usage) == 0
            ? seconds(usage.ru_utime) + seconds(usage.ru_stime) : nil
        return Self(date: Date(), uptime: process.systemUptime, cpuSeconds: cpu,
                    footprint: measured ? cost.footprint : nil, power: power.source,
                    lowPowerMode: process.isLowPowerModeEnabled, thermalState: process.thermalState,
                    batteryPercent: power.percent, charging: power.charging,
                    ticks: highwater_host_ticks(&ticks) ? ticks : nil,
                    memoryBytes: highwater_memory_used(&used) ? used : nil,
                    wakeups: measured ? cost.wakeups : nil, written: measured ? cost.written : nil,
                    assertions: sleepAssertions())
    }

    private static func seconds(_ time: timeval) -> Double {
        Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
    }

    private static func sleepAssertions() -> [String]? {
        var result: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsStatus(&result) == kIOReturnSuccess,
              let values = result?.takeRetainedValue() as? [String: NSNumber] else { return nil }
        return activeAssertions(values)
    }

    static func activeAssertions(_ values: [String: NSNumber]) -> [String]? {
        // Keep system-wide categories only. An absent status is not an inactive assertion.
        let types = [(kIOPMAssertPreventUserIdleSystemSleep as String, "Idle sleep"),
                     (kIOPMAssertPreventUserIdleDisplaySleep as String, "Display sleep"),
                     (kIOPMAssertNetworkClientActive as String, "Network client")]
        let known = types.filter { values[$0.0] != nil }
        guard !known.isEmpty else { return nil }
        return known.compactMap { values[$0.0]?.boolValue == true ? $0.1 : nil }
    }

    private static func readPower() -> (source: PlatformSnapshot.Power, percent: Int?, charging: Bool?) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else {
            return (.unknown, nil, nil)
        }
        let source: PlatformSnapshot.Power = switch type as String {
        case kIOPMACPowerKey: .ac
        case kIOPMBatteryPowerKey: .battery
        case kIOPMUPSPowerKey: .ups
        default: .unknown
        }
        if let devices = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for device in devices {
                guard let item = IOPSGetPowerSourceDescription(info, device)?.takeUnretainedValue()
                        as? [String: Any], item[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                      let capacity = item[kIOPSCurrentCapacityKey] as? Int,
                      let maximum = item[kIOPSMaxCapacityKey] as? Int,
                      maximum > 0, (0...maximum).contains(capacity) else { continue }
                return (source, Int((Double(capacity) * 100 / Double(maximum)).rounded()),
                        item[kIOPSIsChargingKey] as? Bool)
            }
        }
        return (source, nil, nil)
    }

    func snapshot(after previous: Self?) -> PlatformSnapshot {
        var result = PlatformSnapshot(sampledAt: date, footprintBytes: footprint, cpuPercent: nil,
                                      power: power, lowPowerMode: lowPowerMode, thermalState: thermalState,
                                      batteryPercent: batteryPercent, charging: charging,
                                      memoryBytes: memoryBytes, bytesWritten: written,
                                      sleepAssertions: assertions)
        guard let previous else { return result }
        let elapsed = uptime - previous.uptime
        guard elapsed > 0, elapsed <= 45, abs(date.timeIntervalSince(previous.date) - elapsed) < 1
        else { return result }
        result.interval = elapsed
        if let now = cpuSeconds, let old = previous.cpuSeconds, now >= old {
            let rate = 100 * (now - old) / elapsed
            if rate.isFinite { result.cpuPercent = rate }
        }
        if let wakeups, let old = previous.wakeups, wakeups >= old {
            result.idleWakeupsPerSecond = Double(wakeups - old) / elapsed
        }
        if let ticks, let old = previous.ticks {
            let busy = Double(ticks.user &- old.user) + Double(ticks.system &- old.system)
                + Double(ticks.nice &- old.nice)
            let total = busy + Double(ticks.idle &- old.idle)
            if total > 0 { result.systemCPUPercent = 100 * busy / total }
        }
        return result
    }
}
