import Foundation

public struct VolumeDecision: Sendable {
    public let signal: Signal
    public let reserveBytes: Int64
    public let minutesToReserve: Double?
    public var etaMinutes: Int? { minutesToReserve.map { Int(ceil($0)) } }
    public let fastLossBytes: Int64?
    public let nextSampleSeconds: TimeInterval
}

public struct VolumeRule: Sendable {
    private struct Reading: Sendable {
        let t: TimeInterval
        let bytes: Int64
    }
    public var reserveBytes: Int64
    public var warningMinutes: Double = 30
    public var criticalMinutes: Double = 10
    private var samples: [Reading] = []
    private var epoch: Int?
    private var rapidUntil: TimeInterval = -.infinity
    private var inAlert = false
    private var safeSince: TimeInterval?

    public init(reserveBytes: Int64 = 10 << 30, alertOpen: Bool = false) {
        inAlert = alertOpen
        self.reserveBytes = max(0, reserveBytes)
    }

    public mutating func observe(availableBytes: Int64?, at t: TimeInterval, epoch: Int,
                                 coverage: Coverage = .live) -> VolumeDecision {
        let valid = coverage == .live && t.isFinite && (availableBytes ?? -1) >= 0
        let elapsed = samples.last.map { t - $0.t }
        if !valid || self.epoch != epoch || elapsed.map({ $0 <= 0 || $0 > 90 }) == true {
            samples.removeAll(keepingCapacity: true)
            rapidUntil = -.infinity
            safeSince = nil
        }
        self.epoch = epoch
        let reserve = max(0, reserveBytes)
        guard valid, let availableBytes else {
            return VolumeDecision(signal: Signal(.missing, epoch: epoch), reserveBytes: reserve,
                                  minutesToReserve: nil, fastLossBytes: nil, nextSampleSeconds: inAlert ? 5 : 30)
        }
        if let previous = samples.last {
            let dt = t - previous.t
            let drop = previous.bytes - availableBytes
            if (dt <= 35 && drop >= 512 * mib)
                || (previous.t < rapidUntil && dt <= 35 && Double(drop) * 5 >= Double(64 * mib) * dt) {
                rapidUntil = t + 60
            }
        }
        samples.append(Reading(t: t, bytes: availableBytes))
        samples.removeAll { $0.t < t - 335 }
        // Even a misconfigured subsecond timer cannot grow this buffer indefinitely.
        if samples.count > 512 { samples.removeFirst(samples.count - 512) }
        let loss = availableBytes - reserve <= 20 * gib ? fastLoss(ending: t) : nil
        let eta = availableBytes > reserve ? forecast(ending: t, headroom: availableBytes - reserve) : nil
        let floor = min(2 * gib, reserve / 2)
        let severity: Severity
        let reason: String
        if availableBytes <= reserve {
            severity = availableBytes <= floor ? .critical : .warning
            reason = "reserve"
        } else if let eta, eta <= warningMinutes {
            severity = eta <= criticalMinutes ? .critical : .warning
            reason = "forecast"
        } else if loss != nil {
            severity = .warning
            reason = "fastLoss"
        } else {
            severity = .none
            reason = "capacity"
        }
        let safe = availableBytes - reserve >= 2 * gib && loss == nil && (eta ?? .infinity) > warningMinutes + 5
        if severity != .none { inAlert = true }
        if safe {
            if safeSince == nil { safeSince = t }
            if t - (safeSince ?? t) >= 120 { inAlert = false }
        } else { safeSince = nil }
        let signal = Signal(severity != .none ? .trigger : (safe ? .recover : .hold),
                            severity: severity, measured: availableBytes,
                            threshold: availableBytes <= floor ? floor : reserve, reason: reason,
                            recoverySeconds: 120, epoch: epoch, lowerIsWorse: true,
                            evidence: .volume(reserveBytes: reserve, fastLossBytes: loss, minutesToReserve: eta))
        return VolumeDecision(signal: signal, reserveBytes: reserve, minutesToReserve: eta,
                              fastLossBytes: loss, nextSampleSeconds: inAlert || t < rapidUntil ? 5 : 30)
    }

    private func fastLoss(ending t: TimeInterval) -> Int64? {
        let recent = samples.suffix(from: samples.firstIndex { $0.t >= t - 60 } ?? samples.endIndex)
        guard recent.count >= 3, let current = recent.last, let previous = recent.dropLast().last,
              previous.bytes - current.bytes >= 64 * mib else { return nil }
        var declines = 0
        var high = current.bytes
        for (a, b) in zip(recent, recent.dropFirst()) {
            guard b.t - a.t <= 35 else { return nil }
            high = max(high, a.bytes)
            if a.bytes - b.bytes >= 128 * mib { declines += 1 }
        }
        let loss = high - current.bytes
        return declines >= 2 && loss >= 2 * gib ? loss : nil
    }

    private func forecast(ending t: TimeInterval, headroom: Int64) -> Double? {
        var points: [Reading] = []
        for n in (0...5).reversed() {
            let boundary = t - Double(n * 60)
            guard let reading = samples.last(where: { $0.t <= boundary }),
                  boundary - reading.t <= 35 else { return nil }
            points.append(reading)
        }
        let loss = points[0].bytes - points[5].bytes
        guard loss >= 256 * mib else { return nil }
        var rates: [Double] = []
        for (a, b) in zip(points, points.dropFirst()) {
            let elapsed = b.t - a.t
            guard elapsed > 0, elapsed <= 90 else { return nil }
            rates.append(Double(a.bytes - b.bytes) * 60 / elapsed)
        }
        let minimum = Double(16 * mib)
        guard rates.filter({ $0 >= minimum }).count >= 4,
              rates.suffix(2).allSatisfy({ $0 >= minimum }) else { return nil }
        let mean = Double(loss) * 60 / (points[5].t - points[0].t)
        let rate = min(rates.sorted()[2], mean)
        return rate > 0 ? Double(headroom) / rate : nil
    }
}
