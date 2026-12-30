import Foundation

let mib: Int64 = 1 << 20
let gib: Int64 = 1 << 30

public enum Coverage: String, Sendable, Codable {
    case warming, live, partial, stale, paused, unavailable
}

public enum Severity: String, Sendable, Codable, Comparable {
    case none, warning, critical
    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs != rhs && (lhs == .none || rhs == .critical)
    }
}

/// Store only the measured quantities needed to reconstruct the warning.
public enum Evidence: Sendable, Codable, Equatable {
    case listeners(ports: [UInt16], truncated: Bool)
    case volume(reserveBytes: Int64, fastLossBytes: Int64?, minutesToReserve: Double?)
    case growth(fiveMinuteDelta: Int64, hourDelta: Int64, coveredSeconds: TimeInterval)
}

/// A hold keeps an open incident active without starting a new one.
public struct Signal: Sendable, Equatable {
    public enum Condition: Sendable, Equatable {
        case missing, pending, hold, trigger, recover
    }
    public let condition: Condition
    public let severity: Severity
    public let measured: Int64?
    public let threshold: Int64?
    public let reason: String
    public let recoverySeconds: TimeInterval
    public let epoch: Int
    public let lowerIsWorse: Bool
    public let evidence: Evidence?

    public init(_ condition: Condition, severity: Severity = .none,
                measured: Int64? = nil, threshold: Int64? = nil, reason: String = "",
                recoverySeconds: TimeInterval = 0, epoch: Int = 0, lowerIsWorse: Bool = false,
                evidence: Evidence? = nil) {
        self.condition = condition
        self.severity = severity
        self.measured = measured
        self.threshold = threshold
        self.reason = reason
        self.recoverySeconds = max(0, recoverySeconds)
        self.epoch = epoch
        self.lowerIsWorse = lowerIsWorse
        self.evidence = evidence
    }

    /// Evaluate once per project. Prefer specific folders on ties by passing them first.
    public static func combined(_ signals: [Signal]) -> Signal {
        if let firing = signals.filter({ $0.condition == .trigger }).max(by: { $0.severity < $1.severity }) {
            return firing
        }
        for condition in [Condition.missing, .hold, .pending, .recover] {
            if let candidate = signals.first(where: { $0.condition == condition }) { return candidate }
        }
        return Signal(.missing)
    }
}

public enum PressureLevel: Int, Sendable, Codable { case normal, warning, critical }

public struct PressureDecision: Sendable {
    public let signal: Signal
    public let refreshProcesses: Bool
}

public struct PressureRule: Sendable {
    private var previous: PressureLevel?
    private var since: TimeInterval = 0
    private var last: TimeInterval = 0
    private var epoch: Int?
    public var warningSeconds: TimeInterval
    public init(warningSeconds: TimeInterval = 30) { self.warningSeconds = warningSeconds }

    public mutating func observe(_ level: PressureLevel?, at t: TimeInterval, epoch: Int) -> PressureDecision {
        if self.epoch != epoch || t < last { previous = nil }
        self.epoch = epoch
        guard let level, t.isFinite else {
            previous = nil
            return PressureDecision(signal: Signal(.missing, epoch: epoch), refreshProcesses: false)
        }
        last = t
        if level != previous { since = t }
        let refresh = level.rawValue > (previous?.rawValue ?? 0)
        previous = level
        let condition: Signal.Condition
        let severity: Severity
        switch level {
        case .normal: (condition, severity) = (.recover, .none)
        case .warning where t - since < warningSeconds: (condition, severity) = (.pending, .none)
        case .warning: (condition, severity) = (.trigger, .warning)
        case .critical: (condition, severity) = (.trigger, .critical)
        }
        return PressureDecision(signal: Signal(condition, severity: severity,
            measured: Int64(level.rawValue), threshold: 1, reason: "pressure",
            recoverySeconds: 60, epoch: epoch), refreshProcesses: refresh)
    }
}
