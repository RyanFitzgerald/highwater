import Foundation

public struct InvestigationFolder: Sendable, Equatable, Identifiable {
    public let relativePath: String
    public let deltaBytes: Int64
    public let sizeBytes: Int64?
    public var id: String { relativePath }

    public init(relativePath: String, deltaBytes: Int64, sizeBytes: Int64? = nil) {
        self.relativePath = relativePath
        self.deltaBytes = deltaBytes
        self.sizeBytes = sizeBytes
    }
}

public enum AssignmentEvidence: String, Sendable {
    case manual = "Manual correction for this process instance"
    case registered = "Confirmed by run registration"
    case descendant = "Observed child of a registered run"
    case directory = "Working directory in this project"
    case likely = "Likely match from an assigned parent"
    case unknown = "No reliable project match"
    case ambiguous = "Conflicting project evidence"
}

public struct InvestigationWorker: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let pid: Int32?
    public let memoryBytes: Int64?
    public let cpuPercent: Double?
    public let evidence: AssignmentEvidence
    public let exited: Bool
    public let ageSeconds: Int?
    public let initialBytes: Int64?
    public let transferBytes: Int64?

    public init(id: String, name: String, pid: Int32? = nil, memoryBytes: Int64?,
                cpuPercent: Double? = nil, evidence: AssignmentEvidence = .unknown,
                exited: Bool = false, ageSeconds: Int? = nil, initialBytes: Int64? = nil,
                transferBytes: Int64? = nil) {
        self.id = id
        self.name = name
        self.pid = pid
        self.memoryBytes = memoryBytes
        self.cpuPercent = cpuPercent
        self.evidence = evidence
        self.exited = exited
        self.ageSeconds = ageSeconds
        self.initialBytes = initialBytes
        self.transferBytes = transferBytes
    }
}

public enum DiskMetric: String, Sendable {
    case allocation = "Folder allocation"
    case available = "Available space"
    case change = "Disk change"
}

public struct InvestigationSample: Sendable, Equatable, Identifiable {
    public let time: Date
    public let diskBytes: Int64?
    public let memoryBytes: Int64?
    public let folders: [InvestigationFolder]
    public let workers: [InvestigationWorker]
    public let diskGap: Bool
    public let memoryGap: Bool
    public var id: Date { time }

    /// A gap starts a new segment at this reading. A nil value is a missing reading.
    public init(time: Date, diskBytes: Int64? = nil, memoryBytes: Int64? = nil,
                folders: [InvestigationFolder] = [], workers: [InvestigationWorker] = [],
                diskGap: Bool = false, memoryGap: Bool = false) {
        self.time = time
        self.diskBytes = diskBytes
        self.memoryBytes = memoryBytes
        self.folders = folders
        self.workers = workers
        self.diskGap = diskGap
        self.memoryGap = memoryGap
    }
}

public struct InvestigationData: Sendable {
    public let start: Date
    public let end: Date
    public let samples: [InvestigationSample]
    public let folders: [InvestigationFolder]
    public let workers: [InvestigationWorker]
    public let diskMetric: DiskMetric
    public let diskLimit: Int64?
    public let memoryLimit: Int64?
    public let concurrentRuns: Int?
    public let simulated: Bool
    public let runNumber: Int?
    public let rootExit: Date?
    public let partial: Bool

    public init(start: Date, end: Date, samples: [InvestigationSample],
                folders: [InvestigationFolder] = [], workers: [InvestigationWorker] = [],
                diskMetric: DiskMetric = .allocation, diskLimit: Int64? = nil,
                memoryLimit: Int64? = nil, concurrentRuns: Int? = nil, simulated: Bool = false,
                runNumber: Int? = nil, rootExit: Date? = nil, partial: Bool = false) {
        self.start = start
        self.end = max(start, end)
        var seen = Set<Date>()
        self.samples = samples.reversed().filter {
            $0.time >= start && $0.time <= end && seen.insert($0.time).inserted
        }.sorted { $0.time < $1.time }
        self.folders = folders
        self.workers = workers
        self.diskMetric = diskMetric
        self.diskLimit = diskLimit
        self.memoryLimit = memoryLimit
        self.concurrentRuns = concurrentRuns
        self.simulated = simulated
        self.runNumber = runNumber
        self.rootExit = rootExit
        self.partial = partial
    }

    public func nearest(to date: Date) -> InvestigationSample? {
        var low = 0
        var high = samples.count
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].time < date { low = mid + 1 } else { high = mid }
        }
        if low == 0 { return samples.first }
        if low == samples.count { return samples.last }
        return date.timeIntervalSince(samples[low-1].time) < samples[low].time.timeIntervalSince(date)
            ? samples[low-1] : samples[low]
    }
}

enum Resource: Sendable {
    case disk, memory

    func value(_ sample: InvestigationSample) -> Int64? {
        self == .disk ? sample.diskBytes : sample.memoryBytes
    }

    func gap(_ sample: InvestigationSample) -> Bool {
        self == .disk ? sample.diskGap : sample.memoryGap
    }

    func coverage(_ data: InvestigationData) -> String {
        let count = data.samples.lazy.filter { value($0) != nil }.count
        guard count > 0 else { return "No readings" }
        let incomplete = data.partial || count < data.samples.count || data.samples.contains(where: gap)
        let label = count == 1 ? "1 reading" : "\(count) readings"
        return incomplete ? "\(label) · Partial coverage" : label
    }
}

func quantity(_ bytes: Int64?, signed: Bool = false) -> String {
    guard let bytes else { return "—" }
    let magnitude = Double(bytes.magnitude)
    let sign = bytes < 0 ? "−" : signed && bytes > 0 ? "+" : ""
    let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]
    var unit = 0
    var value = magnitude
    while value >= 1024 && unit < units.count - 1 { value /= 1024; unit += 1 }
    return sign + value.formatted(.number.precision(.fractionLength(0...2))) + " " + units[unit]
}
