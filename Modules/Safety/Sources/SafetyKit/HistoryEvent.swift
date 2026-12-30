import Foundation

/// A replay identity has no PID, path or executable. It cannot identify a live process.
public struct Contributor: Codable, Sendable, Equatable, Identifiable {
    public enum Assignment: String, Codable, Sendable {
        case manual, registered, descendant, directory, likely, ambiguous, shared, unassigned, agent
    }
    public let id: UUID
    public let project: UUID?
    public let assignment: Assignment
    public let bytes: Int64
    public let change: Int64?
    public let cpuPercent: Double?
    public let since: Date

    public init(id: UUID, project: UUID?, assignment: Assignment, bytes: Int64,
                change: Int64?, cpuPercent: Double?, since: Date) {
        self.id = id
        self.project = project
        self.assignment = assignment
        self.bytes = bytes
        self.change = change
        self.cpuPercent = cpuPercent
        self.since = since
    }
}

/// Only closed vocabularies, opaque identifiers, times and measured quantities can enter the journal.
public struct HistoryEvent: Sendable, Codable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case reading, summary, window, processObserved, exitObserved, footprint, projectGrowth
        case runStarted, runEnded, remainingWorkers, pressure, swap, volumeLoss
        case alert, recovery, mark, gap, sleep
    }
    public enum Family: String, Codable, Sendable {
        case pressure, memory, cpu, workers, disk, volume, upload, other
    }
    public let id: UUID
    public var kind: Kind
    public var at: Date
    public var project: UUID?
    public var subject: UUID?
    public var family: Family?
    public var coverage: Coverage
    public var startedAt: Date?
    public var recoveredAt: Date?
    public var peakAt: Date?
    public var memoryBytes: Int64?
    public var swapBytes: Int64?
    public var availableBytes: Int64?
    public var cpuPercent: Double?
    public var changeBytes: Int64?
    public var pressure: PressureLevel?
    public var workers: Int?
    public var markedExpected: Bool?
    public var detectionRule: String?
    public var contributors: [Contributor] = []

    public init(_ kind: Kind, at: Date, id: UUID = UUID(), project: UUID? = nil,
                subject: UUID? = nil, coverage: Coverage = .live) {
        self.id = id
        self.kind = kind
        self.at = at
        self.project = project
        self.subject = subject
        self.coverage = coverage
    }

    public var duration: TimeInterval? {
        guard let startedAt, let end = recoveredAt ?? (kind == .alert ? nil : at),
              end >= startedAt else { return nil }
        return end.timeIntervalSince(startedAt)
    }

    public var expires: Date {
        let days: Double
        switch kind {
        case .alert where recoveredAt == nil: return .distantFuture
        case .reading: days = 1
        case .alert, .recovery, .window, .runStarted, .runEnded, .remainingWorkers: days = 14
        default: days = 7
        }
        return (recoveredAt ?? at).addingTimeInterval(days * 86_400)
    }

    public mutating func removeContributors(for project: UUID) {
        let count = contributors.count
        contributors.removeAll { $0.project == project }
        if count != contributors.count { coverage = .partial }
    }
}

/// A change of clock or source breaks a sample interval, even if the wall time looks continuous.
public struct SampleContinuity: Sendable {
    private var last: (date: Date, uptime: Double, epoch: UInt64)?
    public init() {}
    public mutating func observe(at date: Date, uptime: Double, epoch: UInt64,
                                 complete: Bool) -> Date? {
        defer { last = complete && uptime.isFinite ? (date, uptime, epoch) : nil }
        guard let last else { return nil }
        let elapsed = uptime - last.uptime
        let wall = date.timeIntervalSince(last.date)
        guard complete, epoch == last.epoch, elapsed > 0, elapsed <= 25, wall > 0,
              abs(wall - elapsed) <= 3 else { return last.date }
        return nil
    }
}
