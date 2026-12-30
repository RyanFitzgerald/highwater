import Foundation

public struct GrowthDecision: Sendable {
    public let signal: Signal
    public let fiveMinuteDelta: Int64?
    public let hourDelta: Int64?
    public let coveredSeconds: TimeInterval
}

/// Sparse change points. A repeated clean tick advances expiry without allocating a new point.
public struct GrowthRule: Sendable {
    private struct Point: Sendable {
        let t: TimeInterval
        let value: Int64
    }
    public var fiveMinuteBytes: Int64
    public var hourBytes: Int64
    private var points: ArraySlice<Point> = []
    private var epoch: Int?
    private var lastTime: TimeInterval = 0
    private var lastTotal: Int64 = 0
    private var lastRise: TimeInterval?
    private var baseline: TimeInterval = 0

    public init(fiveMinuteBytes: Int64 = 2 << 30, hourBytes: Int64 = 10 << 30) {
        self.fiveMinuteBytes = fiveMinuteBytes
        self.hourBytes = hourBytes
    }

    public mutating func observe(totalBytes: Int64?, at t: TimeInterval, epoch: Int,
                                 coverage: Coverage = .live, relocationBytes: Int64 = 0) -> GrowthDecision {
        guard let totalBytes, totalBytes >= 0, coverage == .live, t.isFinite else {
            return invalidate(epoch: epoch)
        }
        let reset = self.epoch != epoch || t < lastTime || points.isEmpty
        if reset {
            baseline = t
            lastRise = nil
            lastTotal = totalBytes
            self.epoch = epoch
            points = [Point(t: t, value: 0)]
        }
        let (change, overflow) = (totalBytes - lastTotal).subtractingReportingOverflow(
            reset ? 0 : relocationBytes)
        let (value, overflow2) = (points.last?.value ?? 0).addingReportingOverflow(change)
        guard !overflow, !overflow2 else { return invalidate(epoch: epoch) }
        lastTotal = totalBytes
        lastTime = t
        if change > 0 { lastRise = t }
        while points.count > 1 && points[points.startIndex + 1].t <= t - 3600 {
            points.removeFirst()
        }
        if points.startIndex >= 4096 { points = ArraySlice(Array(points)) }
        if change != 0 {
            guard points.count < 4096 else { return invalidate(epoch: epoch) }
            points.append(Point(t: t, value: value))
        }
        // Find the last value at or before the five-minute boundary.
        var lower = points.startIndex
        var upper = points.endIndex
        while upper - lower > 1 {
            let middle = lower + (upper - lower) / 2
            if points[middle].t <= t - 300 { lower = middle } else { upper = middle }
        }
        let shortBase = points[lower]
        let (short, overflow3) = value.subtractingReportingOverflow(shortBase.value)
        let (long, overflow4) = value.subtractingReportingOverflow(points[points.startIndex].value)
        guard !overflow3, !overflow4 else { return invalidate(epoch: epoch) }
        let five = max(1, fiveMinuteBytes)
        let hour = max(1, hourBytes)
        let quiet = t - (lastRise ?? baseline) >= 300
        let condition: Signal.Condition
        if quiet {
            condition = .recover
        } else if short >= five || long >= hour {
            condition = .trigger
        } else if lastRise != nil && short < Self.recoveryLimit(five) && long < Self.recoveryLimit(hour) {
            condition = .recover
        } else {
            condition = .hold
        }
        let useHour = short < five && long >= hour
        let signal = Signal(condition, severity: condition == .trigger ? .warning : .none,
                            measured: useHour ? long : short, threshold: useHour ? hour : five,
                            reason: useHour ? "hour" : "fiveMinutes", epoch: epoch,
                            evidence: .growth(fiveMinuteDelta: short, hourDelta: long, coveredSeconds: t - baseline))
        return GrowthDecision(signal: signal, fiveMinuteDelta: short, hourDelta: long, coveredSeconds: t - baseline)
    }

    private static func recoveryLimit(_ threshold: Int64) -> Int64 {
        // ceil(4 * threshold / 5) without overflow.
        threshold - threshold / 5
    }

    private mutating func invalidate(epoch: Int) -> GrowthDecision {
        points = []
        lastRise = nil
        return GrowthDecision(signal: Signal(.missing, epoch: epoch), fiveMinuteDelta: nil,
                              hourDelta: nil, coveredSeconds: 0)
    }
}
