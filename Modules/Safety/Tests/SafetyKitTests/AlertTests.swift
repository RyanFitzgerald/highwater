import Foundation
import Testing
@testable import SafetyKit

private let warning = Signal(.trigger, severity: .warning, measured: 12)
private let critical = Signal(.trigger, severity: .critical, measured: 20)
private let safe = Signal(.recover, recoverySeconds: 60)
private let missing = Signal(.missing)
private let origin = Date(timeIntervalSince1970: 1234)

private extension AlertEngine {
    mutating func tick(_ signal: Signal, _ t: Double, id: String = "disk") -> AlertDecision {
        evaluate(signal, family: "rule", scopeID: id, at: origin.addingTimeInterval(t), uptime: t)
    }
}

@Test func snoozeAndEscalation() throws {
    var engine = AlertEngine()
    let first = engine.tick(warning, 0)
    #expect(first.shouldNotify)
    let id = try #require(first.incident?.id)
    engine.snooze(id: id, until: origin.addingTimeInterval(3600))
    #expect(engine.tick(critical, 30).shouldNotify)
    #expect(!engine.tick(warning, 40).shouldNotify)
    #expect(!engine.tick(critical, 50).shouldNotify)
    #expect(!engine.tick(critical, 1000).shouldNotify)
    #expect(engine.tick(critical, 3600).shouldNotify)
    #expect(!engine.tick(critical, 4499).shouldNotify)
    #expect(engine.tick(critical, 4500).shouldNotify)
    engine.acknowledge(id: id)
    #expect(!engine.tick(critical, 5400).shouldNotify)
    #expect(engine.active.first?.peak == 20)
}

@Test func recoveryBreaksOnMissingOrEpoch() throws {
    var engine = AlertEngine()
    _ = engine.tick(warning, 0)
    #expect(engine.tick(safe, 10).incident?.state == .recovering)
    let gap = try #require(engine.tick(missing, 70).incident)
    #expect(gap.stale)
    #expect(gap.lastSeen == origin.addingTimeInterval(10))
    #expect(engine.tick(safe, 71).incident?.state == .recovering)
    let newEpoch = Signal(.recover, recoverySeconds: 60, epoch: 1)
    #expect(engine.tick(newEpoch, 131).incident?.state == .recovering)
    #expect(engine.tick(newEpoch, 191).incident?.state == .resolved)
    #expect(engine.active.isEmpty)
    let next = engine.tick(warning, 200)
    #expect(next.incident?.id != gap.id)
    #expect(!next.shouldNotify)
    _ = engine.tick(Signal(.recover), 201)
    #expect(engine.tick(warning, 1101).shouldNotify)
}

@Test func notificationLimitAndRestore() throws {
    var engine = AlertEngine()
    for i in 0...3 {
        let decision = engine.tick(warning, 0, id: String(i))
        #expect(decision.shouldNotify == (i < 3))
    }
    #expect(engine.tick(critical, 1, id: "4").shouldNotify)
    var restored = AlertEngine(restoring: engine.active)
    #expect(restored.active.allSatisfy { $0.stale })
    #expect(!restored.tick(critical, 3, id: "4").shouldNotify)
    #expect(restored.tick(warning, 601, id: "5").shouldNotify)
    let item = try #require(restored.active.first)
    restored.snooze(id: item.id, untilRunEnds: "run")
    #expect(restored.endRun("run").count == 1)
    let muted = restored.evaluate(warning, family: "growth", scopeID: "private", at: origin,
                                  uptime: 602, notificationsEnabled: false)
    #expect(!muted.shouldNotify)
    #expect(muted.incident?.state == .open)
}

@Test func wallClockJumpDoesNotRepeatCritical() {
    var engine = AlertEngine()
    _ = engine.tick(critical, 0)
    let jump = engine.evaluate(critical, family: "rule", scopeID: "disk",
                               at: origin.addingTimeInterval(7200), uptime: 10)
    #expect(!jump.shouldNotify)
    let after = engine.evaluate(critical, family: "rule", scopeID: "disk", at: origin, uptime: 900)
    #expect(after.shouldNotify)
}

@Test func cooldownStartsAtResolutionAndSurvivesRestart() throws {
    var engine = AlertEngine()
    _ = engine.tick(warning, 0)
    let resolved = try #require(engine.tick(Signal(.recover), 3600).incident)
    var restarted = AlertEngine(restoring: [resolved])
    #expect(!restarted.tick(warning, 3610).shouldNotify)
    #expect(restarted.active.count == 1)
    #expect(restarted.tick(critical, 3611).shouldNotify)
}
