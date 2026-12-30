import Foundation
import RunBridge

public struct RunProject: Sendable {
    public let id: String
    public let path: String

    public init(id: String, path: String) {
        self.id = id
        self.path = path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true).path : ""
    }
}

public struct RunIdentity: Hashable, Sendable, Codable {
    public let pid: Int32
    public let startSeconds: UInt64
    public let startMicroseconds: UInt64

    public init(pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }

    func precedes(_ child: RunIdentity) -> Bool {
        (startSeconds, startMicroseconds) <= (child.startSeconds, child.startMicroseconds)
    }
}

public struct RunProcess: Sendable {
    public let identity: RunIdentity
    public let parentPID: Int32
    public let name: String
    public let projectID: String?
    public let footprintBytes: Int64?
    public let shared: Bool
    public let protected: Bool
    public let manual: Bool
    public let executableID: String?

    public init(identity: RunIdentity, parentPID: Int32, name: String, projectID: String?,
                footprintBytes: Int64?, shared: Bool = false, protected: Bool = false, manual: Bool = false,
                executableID: String? = nil) {
        self.identity = identity
        self.parentPID = parentPID
        self.name = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(80))
        self.projectID = projectID
        self.footprintBytes = footprintBytes.flatMap { $0 >= 0 ? $0 : nil }
        self.shared = shared
        self.protected = protected
        self.manual = manual
        self.executableID = executableID?.lowercased()
    }
}

public struct RunRegistration: Sendable {
    public let identity: RunIdentity
    public let projectID: String
    public let runID: String
}

public enum RunState: String, Codable, Sendable {
    case pending, running, ended, unsampled
}

public enum RunIssue: String, Codable, Sendable {
    case memoryBudget, diskBudget, workersStillRunning
}

public struct RunWorker: Sendable, Equatable {
    public let identity: RunIdentity
    public let name: String
    public let parentPID: Int32
    public let footprintBytes: Int64?
    public let isRoot: Bool
    public let ambiguous: Bool
    public let canStop: Bool
    public let canForceQuit: Bool
    public let lastSeen: Date
}

public struct RunOverlap: Sendable, Equatable {
    public let runID: String
    public let startedAt: Date
    public let endedAt: Date?
}

public struct RunSummary: Sendable, Identifiable, Equatable {
    public let id: String
    public let projectID: String
    public let root: RunIdentity
    public let state: RunState
    public let startedAt: Date
    public let endedAt: Date?
    public let duration: TimeInterval
    public let workers: [RunWorker]
    public let observedWorkerCount: Int
    public let peakMemoryBytes: Int64?
    public let memoryBytes: Int64?
    public let startingDiskBytes: Int64?
    public let startingSampleAge: TimeInterval?
    public let diskDeltaBytes: Int64?
    public let peakDiskGrowthBytes: Int64?
    public let memoryLimitBytes: Int64?
    public let diskLimitBytes: Int64?
    public let outboundBytes: Int64?
    public let overlaps: [RunOverlap]
    public let issues: [RunIssue]
    public let survivorBytes: Int64?
    public let partial: Bool
    public let acknowledged: Bool
    public var survivors: [RunWorker] { state == .ended ? workers : [] }
    public var overlappingRunIDs: [String] { overlaps.map(\.runID) }
}

struct VerifiedProcess: Equatable, Sendable {
    let identity: RunIdentity
    let parentPID: Int32
    let image: String
    let executable: String
    let directory: String?
    let restricted: Bool
}

enum Inspection: Sendable {
    case verified(VerifiedProcess), exited, unknown
}

struct RunSystem: Sendable {
    var inspect: @Sendable (Int32, Bool) -> Inspection
    var terminate: @Sendable (Int32) -> Bool
    var forceQuit: @Sendable (Int32) -> Bool = { _ in false }
    var uptime: @Sendable () -> TimeInterval
    var delay: @Sendable () async -> Void

    static let live = RunSystem(inspect: inspectNative, terminate: { pid in
        pid > 1 && pid != getpid() && kill(pid, SIGTERM) == 0
    }, forceQuit: { pid in
        pid > 1 && pid != getpid() && kill(pid, SIGKILL) == 0
    }, uptime: { ProcessInfo.processInfo.systemUptime }, delay: {
        // A cancelled view task must not shorten the verification interval.
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { continuation.resume() }
        }
    })

    static func inspectNative(_ pid: Int32, _ directory: Bool) -> Inspection {
        var info = HWRunIdentity()
        switch hw_run_inspect(pid, directory, &info) {
        case 0: return .exited
        case 1: break
        default: return .unknown
        }
        func string<T>(_ field: inout T) -> String? {
            withUnsafeBytes(of: &field) { bytes in
                String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
            }
        }
        guard let path = string(&info.image) else { return .unknown }
        let cwd = directory ? string(&info.cwd) : nil
        if directory && cwd == nil { return .unknown }
        let id = RunIdentity(pid: pid, startSeconds: info.seconds, startMicroseconds: info.micros)
        let uuid = UUID(uuid: info.uuid).uuidString.lowercased()
        let name = (path as NSString).lastPathComponent
        let restricted = uuid == "00000000-0000-0000-0000-000000000000"
            || ["/System/", "/usr/libexec/", "/sbin/", "/usr/sbin/"].contains(where: path.hasPrefix)
            || ["launchd", "loginwindow", "WindowServer", "Finder", "Terminal", "iTerm2", "tmux",
                "screen", "Code", "Highwater", "highwater", "Dock"].contains(name)
        // Retain an in-session fingerprint only. Do not retain executable paths.
        return .verified(VerifiedProcess(identity: id, parentPID: info.parent,
            image: uuid + "." + String(path.hashValue), executable: name,
            directory: cwd, restricted: restricted))
    }
}
