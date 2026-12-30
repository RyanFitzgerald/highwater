import Foundation

public struct ProcessProject: Sendable, Equatable {
    public let id: String
    public let path: String
    public let memoryBudgetBytes: Int64?

    public init(id: String, path: String, memoryBudgetBytes: Int64? = nil) {
        self.id = id
        self.path = path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true).standardized.path : ""
        self.memoryBudgetBytes = memoryBudgetBytes.flatMap { $0 > 0 ? $0 : nil }
    }

    public static var suggestedBudgetBytes: Int64 {
        Int64(ProcessInfo.processInfo.physicalMemory / 4)
    }
}

public struct ProcessInstanceID: Hashable, Sendable, Codable {
    public let sessionID: UUID
    public let pid: Int32
    public let startSeconds: UInt64
    public let startMicroseconds: UInt64

    public init(sessionID: UUID, pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64) {
        self.sessionID = sessionID
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }

    var started: TimeInterval { Double(startSeconds) + Double(startMicroseconds) / 1e6 }

    func canParent(_ child: Self) -> Bool {
        sessionID == child.sessionID && pid != child.pid &&
            (startSeconds, startMicroseconds) <= (child.startSeconds, child.startMicroseconds)
    }
}

public struct ProcessRegistration: Sendable, Equatable {
    public let id: ProcessInstanceID
    public let projectID: String
    public let runID: String

    public init(id: ProcessInstanceID, projectID: String, runID: String) {
        self.id = id
        self.projectID = projectID
        self.runID = runID
    }
}

public enum ProcessCoverage: String, Sendable, Codable {
    case warming, live, partial, stale, paused, unavailable
}

public enum OwnershipEvidence: String, Sendable, Codable {
    case manual, registered, descendant, directory, likely, ambiguous, shared, unassigned

    public var budgetEligible: Bool {
        switch self {
        case .manual, .registered, .descendant, .directory: true
        default: false
        }
    }
}

public struct ProcessIdentity: Sendable, Equatable {
    public let id: ProcessInstanceID
    public let parentPID: Int32
    public let name: String
    public let executableID: String?
    public let realUID: UInt32
    public let effectiveUID: UInt32
    public let isSharedLauncher: Bool
    public let directoryProjectID: String?
    public let directoryAvailable: Bool
    public let directoryAmbiguous: Bool
    public internal(set) var terminal: UInt32? = nil
    var hostedDevices: [UInt32] = []
    var detachedOrcaHost = false
}

public struct ProcessSample: Sendable, Identifiable {
    public let identity: ProcessIdentity
    public var id: ProcessInstanceID { identity.id }
    public var parentPID: Int32 { identity.parentPID }
    public var name: String { identity.name }
    public var executableID: String? { identity.executableID }
    public var realUID: UInt32 { identity.realUID }
    public var effectiveUID: UInt32 { identity.effectiveUID }
    public var isSharedLauncher: Bool { identity.isSharedLauncher }
    public var directoryProjectID: String? { identity.directoryProjectID }
    public var directoryAvailable: Bool { identity.directoryAvailable }
    public var directoryAmbiguous: Bool { identity.directoryAmbiguous }

    public let projectID: String?
    public let runID: String?
    public let evidence: OwnershipEvidence
    public let footprintBytes: Int64?
    public let cpuPercent: Double?
    public let cpuFiveMinutePercent: Double?
    public let fastGrowth: Bool
    public let possibleLeak: Bool
    public let minuteLows: [Int64]
    public let halfMinuteMedians: [Int64]
    public let listeningPorts: [UInt16]
    public let deletedOpenBytes: Int64?
    public internal(set) var diskBytesWritten: UInt64? = nil
    public let resourceCoverage: ProcessCoverage
    public let coverage: ProcessCoverage
}

public struct ProjectSample: Sendable, Identifiable {
    public var id: String { projectID }
    public let projectID: String
    public let footprintBytes: Int64?
    public let likelyBytes: Int64
    public let budgetEligibleBytes: Int64?
    public let budgetExceeded: Bool
    public let cpuPercent: Double?
    public let cpuFiveMinutePercent: Double?
    public let highCPU: Bool
    public let newWorkerCount: Int
    public let survivingWorkerCount: Int
    public let busiestParentPID: Int32?
    public let workerBurst: Bool
    public let continuingGrowthBytes: Int64?
    public let newWorkerBytes: Int64?
    public let deletedOpenBytes: Int64?
    public let resourceCoverage: ProcessCoverage
    public let coverage: ProcessCoverage
}

public struct DuplicateServer: Sendable {
    public let projectID: String
    public let name: String
    public let instances: [ProcessInstanceID]
    public let ports: [UInt16]
}

public struct ProcessSnapshot: Sendable {
    public let observedAt: Date
    public let uptime: TimeInterval
    public let epoch: UInt64
    public let coverage: ProcessCoverage
    public let censusComplete: Bool
    public let processes: [ProcessSample]
    public let projects: [ProjectSample]
    public let confirmedExits: [ProcessInstanceID]
    public let swapUsedBytes: Int64?
    public let swapTotalBytes: Int64?
    public let duplicateServers: [DuplicateServer]
}

struct Counter: Equatable {
    let user: Double
    let system: Double
}

struct Reading {
    let identity: ProcessIdentity
    let bytes: Int64?
    let cpu: Counter?
    var diskBytesWritten: UInt64? = nil
    var id: ProcessInstanceID { identity.id }
}

struct FileID: Hashable {
    let device: UInt32
    let inode: UInt64
}

struct Resources {
    var ports: Set<UInt16> = []
    var files: [FileID: Int64] = [:]
    var complete = true
}

extension Sequence where Element == Int64 {
    func byteSum() -> Int64? {
        var sum: Int64 = 0
        for value in self {
            let result = sum.addingReportingOverflow(value)
            guard !result.overflow else { return nil }
            sum = result.partialValue
        }
        return sum
    }
}
