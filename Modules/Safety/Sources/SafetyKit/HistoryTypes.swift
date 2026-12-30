import Foundation

public struct Metric: Sendable {
    public let scopeID: String
    public let kind: String
    public let at: Date
    public let value: Int64
    public let epoch: Int
    public let coverage: Coverage
    public let projectID: String?

    public init(scopeID: String, kind: String, at: Date, value: Int64, epoch: Int,
                coverage: Coverage = .live, projectID: String? = nil) {
        self.scopeID = scopeID
        self.kind = kind
        self.at = at
        self.value = value
        self.epoch = epoch
        self.coverage = coverage
        self.projectID = projectID
    }
}

public struct MetricBucket: Sendable, Equatable {
    public let start: Date
    public let minimum: Int64
    public let maximum: Int64
    public let last: Int64
    public let count: Int
    public let coverage: Coverage
    public let resolutionSeconds: Int
    public let epoch: Int

    func merging(_ newer: Self, sum: Bool) throws -> Self {
        let lastValue: Int64
        if sum {
            let (value, overflow) = last.addingReportingOverflow(newer.last)
            guard !overflow else { throw HistoryError.invalidInput }
            lastValue = value
        } else {
            lastValue = newer.last
        }
        let interval = Int(newer.start.timeIntervalSince(start)) + newer.resolutionSeconds
        let contiguous = coverage == newer.coverage && epoch == newer.epoch
            && interval == resolutionSeconds + newer.resolutionSeconds
        return Self(start: start, minimum: min(minimum, newer.minimum), maximum: max(maximum, newer.maximum),
                    last: lastValue, count: count + newer.count, coverage: contiguous ? coverage : .partial,
                    resolutionSeconds: interval, epoch: newer.epoch)
    }
}

public struct Mark: Sendable, Codable, Equatable {
    public let at: Date
    public var projects: [String: Int64]
    public var volumes: [String: Int64]
    public var coverage: Coverage
    public var epochs: [String: Int]

    public init(at: Date, projects: [String: Int64], volumes: [String: Int64],
                coverage: Coverage = .live, epochs: [String: Int] = [:]) {
        self.at = at
        self.projects = projects
        self.volumes = volumes
        self.coverage = coverage
        self.epochs = epochs
    }
}

public struct HistoryDiagnostics: Sendable {
    public let totalBytes: Int64
    public let reusableBytes: Int64
    public let detailLimited: Bool
    public let overBudget: Bool
    public let writesPaused: Bool
    public let softLimitBytes: Int64
    public let hardLimitBytes: Int64
}
