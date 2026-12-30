import Foundation

public struct DiskRoot: Sendable, Equatable {
    public let id: String
    public let path: String
    public let exclusions: [String]

    public init(id: String, path: String, exclusions: [String] = []) {
        self.id = id
        self.path = path
        self.exclusions = exclusions
    }
}

public enum DiskHealth: String, Sendable {
    case warming, live, partial, stale, paused, unavailable
}

public struct DiskFile: Sendable {
    public let name: String
    public let bytes: Int64
    public let deltaBytes: Int64?
}

public struct DiskChange: Sendable {
    public let relativePath: String
    public let deltaBytes: Int64
    public let time: Date
    public let movedOrAdded: Bool
    public let directBytes: Int64?
    public let fileCountDelta: Int
    public let largestFiles: [DiskFile]
}

public struct DiskFolder: Sendable {
    public let path: String
    public let bytes: Int64
}

public struct DiskDiagnostics: Sendable {
    /// Only for scan progress. Never used as a baseline, a delta or an alert.
    public internal(set) var scannedBytes: Int64?
    public internal(set) var indexedDirectories = 0
    public internal(set) var indexedFiles: Int?
    public internal(set) var largestFolders = [DiskFolder]()
    public internal(set) var queueDepth = 0
    /// Highest combined dirty path count across all roots since the last stop or reset.
    public internal(set) var peakQueueDepth = 0
    public internal(set) var coalesced = 0
    public internal(set) var lost = 0
    public internal(set) var reconciliations = 0
    public internal(set) var scanSeconds: Double = 0
    public internal(set) var databaseBytes: Int64 = 0
    public internal(set) var walBytes: Int64 = 0
    public internal(set) var memoryOnly = false
    public internal(set) var detailTruncated = false
    public internal(set) var resumedFromCursor = false
}

public struct DiskRelocation: Sendable {
    public let from: String
    public let to: String
}

public struct DiskSnapshot: Sendable {
    public let id: String
    public let totalBytes: Int64
    public let inclusiveBytes: Int64
    public let health: DiskHealth
    public let reason: String?
    public let lastUpdate: Date?
    public let epoch: UUID
    public let filesVisited: Int
    public let directoriesVisited: Int
    public let diagnostics: DiskDiagnostics
    public let deltaBytes: Int64
    public let changes: [DiskChange]
    public let relocations: [DiskRelocation]
}
