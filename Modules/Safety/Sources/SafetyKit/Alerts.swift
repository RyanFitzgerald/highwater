import Foundation

public enum IncidentState: String, Codable, Sendable {
    case pending, open, recovering, resolved
}

public struct Incident: Sendable, Codable, Identifiable, Equatable {
    public let id: String
    public let family: String
    public let scopeID: String
    public let projectID: String?
    public fileprivate(set) var state: IncidentState
    public fileprivate(set) var severity: Severity
    public let firstSeen: Date
    public fileprivate(set) var lastSeen: Date
    public fileprivate(set) var peak: Int64?
    public fileprivate(set) var measured: Int64?
    public fileprivate(set) var threshold: Int64?
    public fileprivate(set) var reason: String
    public fileprivate(set) var evidence: Evidence?
    public fileprivate(set) var stale = false
    public fileprivate(set) var resolvedAt: Date?
    public fileprivate(set) var lastNotified: Date?
    public fileprivate(set) var snoozedUntil: Date?
    public fileprivate(set) var snoozedRunID: String?
    public fileprivate(set) var acknowledged = false
    fileprivate var brokeSnooze = false

    public var isActive: Bool { state == .open || state == .recovering }
}

public struct AlertDecision: Sendable {
    public let incident: Incident?
    public let shouldNotify: Bool
    public let changed: Bool
}

public struct AlertEngine: Sendable {
    private struct Key: Hashable, Sendable {
        let family: String
        let scopeID: String
    }
    private struct Recovery: Sendable {
        let epoch: Int
        let since: TimeInterval
        let last: TimeInterval
    }
    private var entries: [Key: Incident] = [:]
    private var recovery: [Key: Recovery] = [:]
    // Prefer elapsed time while the process runs. Only restored timers use wall time.
    private struct Stamp: Sendable {
        let date: Date
        let uptime: TimeInterval?
        func elapsed(at now: Date, uptime current: TimeInterval) -> TimeInterval {
            if let uptime, current >= uptime { return current - uptime }
            return now.timeIntervalSince(date)
        }
    }
    private var ordinary: [Stamp] = []
    private var cooldown: [Key: Stamp] = [:]

    public init(restoring incidents: [Incident] = []) {
        for var incident in incidents.sorted(by: { $0.firstSeen < $1.firstSeen }) {
            let key = Key(family: incident.family, scopeID: incident.scopeID)
            if let date = incident.lastNotified {
                let stamp = Stamp(date: date, uptime: nil)
                cooldown[key] = stamp
                if incident.severity != .critical { ordinary.append(stamp) }
            }
            if incident.state == .pending { continue }
            if incident.severity != .none, let resolved = incident.resolvedAt {
                cooldown[key] = Stamp(date: resolved, uptime: nil)
            }
            if incident.isActive { incident.stale = true }
            entries[key] = incident
        }
        ordinary = Array(ordinary.sorted { $0.date < $1.date }.suffix(3))
    }

    public var active: [Incident] {
        entries.values.filter(\.isActive).sorted {
            if $0.severity != $1.severity { return $0.severity > $1.severity }
            if $0.firstSeen != $1.firstSeen { return $0.firstSeen < $1.firstSeen }
            return $0.id < $1.id
        }
    }

    /// Evaluate once per family and scope. Persist changed decisions even when notifications are disabled.
    public mutating func evaluate(_ signal: Signal, family: String, scopeID: String, at now: Date,
                                  uptime: TimeInterval, projectID: String? = nil,
                                  notificationsEnabled: Bool = true) -> AlertDecision {
        let key = Key(family: family, scopeID: scopeID)
        let previous = entries[key]
        let priorRecovery = recovery.removeValue(forKey: key)
        let noChange = AlertDecision(incident: nil, shouldNotify: false, changed: false)
        if signal.condition == .missing || !uptime.isFinite {
            guard var item = previous, item.state != .resolved else { return noChange }
            item.stale = true
            entries[key] = item
            return AlertDecision(incident: item, shouldNotify: false, changed: item != previous)
        }

        let firing = signal.condition == .trigger && signal.severity != .none
        if !firing && signal.condition != .pending && previous?.isActive != true {
            guard var pending = previous, pending.state == .pending else { return noChange }
            pending.state = .resolved
            pending.resolvedAt = now
            pending.lastSeen = now
            entries[key] = pending
            return AlertDecision(incident: pending, shouldNotify: false, changed: true)
        }

        var item: Incident
        if let previous, previous.state != .resolved {
            item = previous
        } else {
            let id = "\(family.utf8.count):\(family)\(scopeID):\(now.timeIntervalSinceReferenceDate.bitPattern)"
            item = Incident(id: id, family: family, scopeID: scopeID, projectID: projectID,
                            state: .pending, severity: .none, firstSeen: now, lastSeen: now,
                            peak: nil, measured: nil, threshold: nil, reason: signal.reason,
                            snoozedUntil: previous?.snoozedUntil, snoozedRunID: previous?.snoozedRunID,
                            brokeSnooze: previous?.brokeSnooze ?? false)
        }
        item.stale = false
        item.lastSeen = now
        let opening = !item.isActive
        let escalation = !opening && signal.severity > item.severity
        var notify = false
        if firing {
            item.state = .open
            item.severity = signal.severity
            item.reason = signal.reason
            item.evidence = signal.evidence
            item.measured = signal.measured
            item.threshold = signal.threshold
            if let value = signal.measured {
                item.peak = signal.lowerIsWorse ? min(item.peak ?? value, value) : max(item.peak ?? value, value)
            }
            let critical = signal.severity == .critical
            let snoozed = (item.snoozedUntil ?? .distantPast) > now || item.snoozedRunID != nil
            let breaksSnooze = critical && escalation && !item.brokeSnooze
            let cooled = cooldown[key].map { $0.elapsed(at: now, uptime: uptime) >= 900 } ?? true
            ordinary.removeAll { $0.elapsed(at: now, uptime: uptime) >= 600 }
            if notificationsEnabled && (!snoozed || breaksSnooze)
                && (escalation || (cooled && (opening || (critical && !item.acknowledged))))
                && (critical || ordinary.count < 3) {
                notify = true
                if snoozed { item.brokeSnooze = true }
                item.lastNotified = now
                let stamp = Stamp(date: now, uptime: uptime)
                cooldown[key] = stamp
                if !critical { ordinary.append(stamp) }
            }
        } else if signal.condition == .recover {
            let since: TimeInterval
            if let priorRecovery, priorRecovery.epoch == signal.epoch, priorRecovery.last <= uptime {
                since = priorRecovery.since
            } else { since = uptime }
            if uptime - since >= signal.recoverySeconds {
                item.state = .resolved
                item.resolvedAt = now
                cooldown[key] = Stamp(date: now, uptime: uptime)
            } else {
                item.state = .recovering
                recovery[key] = Recovery(epoch: signal.epoch, since: since, last: uptime)
            }
        } else if item.isActive {
            item.state = .open
        }
        entries[key] = item
        // The live clock advances on every tick. Persist evidence changes and minute heartbeats.
        var baseline = previous
        if let previous, floor(previous.lastSeen.timeIntervalSince1970 / 60) == floor(now.timeIntervalSince1970 / 60) {
            baseline?.lastSeen = now
        }
        return AlertDecision(incident: item, shouldNotify: notify, changed: baseline != item)
    }

    @discardableResult
    public mutating func snooze(id: String, until: Date) -> Incident? {
        update(id) { item in
            item.snoozedUntil = until
            item.snoozedRunID = nil
            item.brokeSnooze = false
        }
    }

    @discardableResult
    public mutating func snooze(id: String, untilRunEnds runID: String) -> Incident? {
        update(id) { item in
            item.snoozedRunID = runID
            item.snoozedUntil = nil
            item.brokeSnooze = false
        }
    }

    @discardableResult
    public mutating func endRun(_ runID: String) -> [Incident] {
        entries.values.filter { $0.snoozedRunID == runID }.compactMap { item in
            update(item.id) { $0.snoozedRunID = nil }
        }
    }

    @discardableResult
    public mutating func acknowledge(id: String) -> Incident? {
        update(id) { $0.acknowledged = true }
    }

    /// Close the exact warning the user reviewed without reporting a measured recovery.
    public mutating func markExpected(id: String, at now: Date) -> Incident? {
        guard let (key, item) = entries.first(where: { $0.value.id == id }),
              item.isActive, !item.stale, item.severity == .warning else { return nil }
        recovery[key] = nil
        return update(id) {
            $0.acknowledged = true
            $0.state = .resolved
            $0.resolvedAt = max(now, $0.lastSeen)
        }
    }

    public mutating func remove(scopeID: String) {
        for (key, item) in entries where key.scopeID == scopeID || item.projectID == scopeID {
            entries.removeValue(forKey: key)
            recovery.removeValue(forKey: key)
            cooldown.removeValue(forKey: key)
        }
    }

    public mutating func prune(at now: Date) {
        for (key, item) in entries where item.state == .resolved && item.snoozedRunID == nil
            && (item.snoozedUntil ?? .distantPast) <= now && now.timeIntervalSince(item.lastSeen) >= 900 {
            entries.removeValue(forKey: key)
            cooldown.removeValue(forKey: key)
        }
    }

    private mutating func update(_ id: String, _ body: (inout Incident) -> Void) -> Incident? {
        guard let key = entries.first(where: { $0.value.id == id })?.key, var item = entries[key] else { return nil }
        body(&item)
        entries[key] = item
        return item
    }
}
