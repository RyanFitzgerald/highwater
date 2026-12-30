import Foundation
import Testing
@testable import SafetyKit

private struct Vector: Decodable {
    let id: String
    let rule: String
    let values: [Int64]
    let eta: Int?
    let severity: Severity?
    let gap: Bool?
}

@Test func specificationVolumeVectors() throws {
    let url = try #require(Bundle.module.url(forResource: "rules", withExtension: "json", subdirectory: "Fixtures"))
    let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url)).filter { $0.rule == "volume" }
    #expect(vectors.count == 8)
    for vector in vectors {
        var rule = VolumeRule()
        var result: VolumeDecision?
        for (i, value) in vector.values.enumerated() {
            result = rule.observe(availableBytes: value * mib, at: Double(i * 60),
                                  epoch: vector.gap == true && i >= 3 ? 2 : 1)
        }
        #expect(result?.etaMinutes == vector.eta, "\(vector.id)")
        #expect(result?.signal.severity == vector.severity, "\(vector.id)")
    }
}

@Test func volumeCadenceAndJump() {
    var rule = VolumeRule()
    let first = rule.observe(availableBytes: 29 * gib, at: 0, epoch: 1)
    #expect(first.nextSampleSeconds == 30)
    let second = rule.observe(availableBytes: 27 * gib + 512 * mib, at: 30, epoch: 1)
    #expect(second.nextSampleSeconds == 5)
    let third = rule.observe(availableBytes: 26 * gib + 768 * mib, at: 35, epoch: 1)
    #expect(third.signal.severity == .warning)
    #expect(third.fastLossBytes == 2304 * mib)
    #expect(third.etaMinutes == nil)
    #expect(third.nextSampleSeconds == 5)
    var control = VolumeRule()
    _ = control.observe(availableBytes: 29 * gib, at: 0, epoch: 0)
    _ = control.observe(availableBytes: 26 * gib + 768 * mib, at: 30, epoch: 0)
    for t in stride(from: 35, through: 90, by: 5) {
        let step = control.observe(availableBytes: 26 * gib + 768 * mib, at: Double(t), epoch: 0)
        #expect(step.signal.severity == .none)
        #expect(step.nextSampleSeconds == (t < 90 ? 5 : 30))
    }
}

@Test func rawForecastBoundariesAndGaps() {
    var rule = VolumeRule()
    // The first observation is ten seconds before the first boundary.
    for t in [-10, 24, 54, 85, 118, 145, 180, 210, 240, 270, 300] {
        let bytes = 28 * gib + Int64(300 - t) * 20 * mib
        let result = rule.observe(availableBytes: bytes, at: Double(t), epoch: 0)
        if t == 300 {
            #expect(result.etaMinutes == 16)
            #expect(result.minutesToReserve == 15.36)
        }
    }
    #expect(rule.observe(availableBytes: nil, at: 301, epoch: 0).signal.condition == .missing)
    #expect(rule.observe(availableBytes: 26 * gib, at: 305, epoch: 0).etaMinutes == nil)
    for times in [[0, 60, 120, 180, 271, 300], [0, 24, 90, 120, 180, 240, 300],
                  [0, 60, 120, 180, 144, 240, 300]] {
        var gap = VolumeRule()
        for t in times {
            let result = gap.observe(availableBytes: 28 * gib - Int64(t) * 20 * mib, at: Double(t), epoch: 1)
            #expect(result.etaMinutes == nil)
        }
    }
}

@Test func reserveAndRecoveryCadence() {
    var rule = VolumeRule(reserveBytes: 2 * gib)
    #expect(rule.observe(availableBytes: gib, at: 0, epoch: 0).signal.severity == .critical)
    #expect(rule.observe(availableBytes: gib + 1, at: 5, epoch: 0).signal.severity == .warning)
    #expect(rule.observe(availableBytes: 4 * gib - 1, at: 10, epoch: 0).signal.condition == .hold)
    for t in stride(from: 15, through: 135, by: 5) {
        let result = rule.observe(availableBytes: 4 * gib, at: Double(t), epoch: 0)
        #expect(result.nextSampleSeconds == (t == 135 ? 30 : 5))
    }
    #expect(rule.observe(availableBytes: -1, at: 140, epoch: 0).signal.condition == .missing)
    #expect(rule.observe(availableBytes: 0, at: 145, epoch: 1).signal.severity == .critical)
}

@Test func diskWindowAndQuietReopen() {
    var rule = GrowthRule()
    let first = rule.observe(totalBytes: 20 * gib, at: 0, epoch: 0)
    #expect(first.fiveMinuteDelta == 0)
    let spike = rule.observe(totalBytes: 31 * gib, at: 2, epoch: 0)
    #expect(spike.signal.severity == .warning)
    #expect(rule.observe(totalBytes: 31 * gib, at: 301.99, epoch: 0).fiveMinuteDelta == 11 * gib)
    let expired = rule.observe(totalBytes: 31 * gib, at: 302, epoch: 0)
    #expect(expired.fiveMinuteDelta == 0)
    #expect(expired.hourDelta == 11 * gib)
    #expect(expired.signal.condition == .recover)
    #expect(rule.observe(totalBytes: 31 * gib, at: 400, epoch: 0).signal.severity == .none)
    #expect(rule.observe(totalBytes: 31 * gib + 1, at: 402, epoch: 0).signal.reason == "hour")
    #expect(rule.observe(totalBytes: 30 * gib, at: 3602, epoch: 0).hourDelta == -gib)
}

@Test func movesAndLostCoverage() {
    var rule = GrowthRule()
    _ = rule.observe(totalBytes: 0, at: 0, epoch: 0)
    let moved = rule.observe(totalBytes: 80 * gib, at: 10, epoch: 0, relocationBytes: 80 * gib)
    #expect(moved.fiveMinuteDelta == 0)
    #expect(rule.observe(totalBytes: 82 * gib, at: 12, epoch: 0).signal.severity == .warning)
    #expect(rule.observe(totalBytes: 0, at: 15, epoch: 0, coverage: .partial).fiveMinuteDelta == nil)
    #expect(rule.observe(totalBytes: 90 * gib, at: 20, epoch: 0).fiveMinuteDelta == 0)
    #expect(rule.observe(totalBytes: 100 * gib, at: 25, epoch: 1).fiveMinuteDelta == 0)
    #expect(rule.observe(totalBytes: Int64.max, at: 27, epoch: 1, relocationBytes: .min).signal.condition == .missing)
    let merged = Signal.combined([moved.signal, Signal(.trigger, severity: .warning), Signal(.hold)])
    #expect(merged.severity == .warning)
}

@Test func pressureNeedsValidSignals() {
    var rule = PressureRule()
    #expect(rule.observe(nil, at: 0, epoch: 0).signal.condition == .missing)
    #expect(rule.observe(.warning, at: 5, epoch: 0).refreshProcesses)
    #expect(rule.observe(.warning, at: 34, epoch: 0).signal.condition == .pending)
    #expect(rule.observe(.warning, at: 35, epoch: 0).signal.severity == .warning)
    let critical = rule.observe(.critical, at: 36, epoch: 0)
    #expect(critical.refreshProcesses)
    #expect(critical.signal.severity == .critical)
    #expect(!rule.observe(.critical, at: 37, epoch: 0).refreshProcesses)
    #expect(rule.observe(.normal, at: 40, epoch: 0).signal.recoverySeconds == 60)
    #expect(rule.observe(.warning, at: 45, epoch: 1).signal.condition == .pending)
}
