import DarwinBridge
import Foundation

private func string<T>(_ buffer: inout T) -> String {
    withUnsafeBytes(of: &buffer) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

struct Census {
    var rows: [Reading]
    var listed: Set<Int32>
    var complete: Bool
    var unavailable = false
    var unknown: Set<Int32> = []
}

struct Native {
    private struct Directory {
        let project: String?
        let available: Bool
        let ambiguous: Bool
        let refresh: TimeInterval
        let executable: String?
        let parent: Int32
    }

    private static let terminalHosts: Set<String> = [
        "Terminal", "iTerm2", "ghostty", "Ghostty", "kitty", "WezTerm", "Warp", "T3 Code", "T3 Code (Beta)"
    ]
    let session: UUID
    private var cache: [ProcessInstanceID: Directory] = [:]
    private var roots: [String: String] = [:]
    private var canonical = DirectoryMatcher([])
    private var cursor = 0
    private let capable: Bool

    init(session: UUID) {
        self.session = session
        var info = HWProcess()
        var usage = HWUsage()
        capable = hw_process(getpid(), &info) == 1 && hw_usage(getpid(), &usage) &&
            info.seconds != 0 && usage.footprint > 0
    }

    mutating func invalidate() { cache.removeAll(); roots.removeAll(); canonical = DirectoryMatcher([]) }

    static func swap() -> (used: Int64?, total: Int64?) {
        var used: Int64 = 0, total: Int64 = 0
        return hw_swap(&used, &total) ? (used, total) : (nil, nil)
    }

    private func instance(_ process: HWProcess) -> ProcessInstanceID {
        ProcessInstanceID(sessionID: session, pid: process.pid, startSeconds: process.seconds,
                          startMicroseconds: process.microseconds)
    }

    private func valid(_ item: ProcessIdentity) -> Bool {
        var after = HWProcess()
        guard hw_process(item.id.pid, &after) == 1, instance(after) == item.id,
              after.parent == item.parentPID, string(&after.name) == item.name else { return false }
        if let executable = item.executableID {
            var usage = HWUsage()
            guard hw_usage(item.id.pid, &usage), string(&usage.uuid) == executable else { return false }
        }
        return true
    }

    private func directory(_ pid: Int32, matcher: DirectoryMatcher) -> (String?, Bool, Bool) {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard hw_directory(pid, &path, Int32(MAXPATHLEN)),
              let cwd = path.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) }) else {
            return (nil, false, false)
        }
        let match = matcher.match(cwd)
        return (match.project, true, match.ambiguous)
    }

    private mutating func read(_ info: HWProcess, matcher: DirectoryMatcher,
                               now: TimeInterval, refresh: Bool, allowCLI: Bool = false) -> Reading? {
        let id = instance(info)
        var copy = info
        let name = string(&copy.name)
        if !allowCLI && ["highwater", "highwaterapp", "highwaterhelper"].contains(name.lowercased()) {
            return nil
        }
        var usage = HWUsage()
        let available = hw_usage(id.pid, &usage)
        let uuid = string(&usage.uuid)
        let executable = uuid.isEmpty ? nil : uuid
        let evidence: Directory
        if !refresh, let entry = cache[id], entry.refresh > now, entry.executable == executable,
           entry.parent == info.parent {
            evidence = entry
        } else {
            let (project, success, ambiguous) = directory(id.pid, matcher: matcher)
            // Stagger the first refresh. Keep only the selected project match.
            let ttl = cache[id] == nil ? 10 + Double(id.pid % 51) : 60
            evidence = Directory(project: project, available: success, ambiguous: ambiguous, refresh: now + (success ? ttl : 10),
                                 executable: executable, parent: info.parent)
        }
        var identity = ProcessIdentity(id: id, parentPID: info.parent, name: name, executableID: executable,
                                       realUID: info.real_uid, effectiveUID: info.effective_uid,
                                       isSharedLauncher: Ownership.shared(name),
                                       directoryProjectID: evidence.project, directoryAvailable: evidence.available,
                                       directoryAmbiguous: evidence.ambiguous)
        if info.terminal != UInt32.max && info.terminal != 0 { identity.terminal = info.terminal }
        if ["Orca Agents", "orca-terminal-host"].contains(name) {
            identity.detachedOrcaHost = hw_orca_host(info.pid)
        }
        if !allowCLI && (identity.detachedOrcaHost || Self.terminalHosts.contains(name)) {
            var devices = [UInt32](repeating: 0, count: 128)
            let count = hw_terminal_devices(info.pid, &devices, 128)
            identity.hostedDevices = Array(devices.prefix(Int(count)))
        }
        guard valid(identity) else { return nil }
        if !allowCLI { cache[id] = evidence }
        return Reading(identity: identity, bytes: available ? Int64(exactly: usage.footprint) : nil,
                       cpu: available ? Counter(user: usage.user_seconds, system: usage.system_seconds) : nil,
                       diskBytesWritten: available ? usage.disk_bytes_written : nil)
    }

    mutating func inspect(_ pid: Int32, projects: [ProcessProject]) -> ProcessIdentity? {
        var info = HWProcess()
        guard capable, pid != getpid(), hw_process(pid, &info) == 1 else { return nil }
        return read(info, matcher: DirectoryMatcher(projects).canonicalized(), now: ProcessInfo.processInfo.systemUptime,
                    refresh: true, allowCLI: true)?.identity
    }

    private func list(ownUID: Bool) -> (Set<Int32>, Bool) {
        var capacity = min(131072, max(1024, Int(hw_pids(nil, 0, ownUID)) + 256))
        var last: Set<Int32> = []
        for _ in 0..<3 {
            var pids = [Int32](repeating: 0, count: capacity)
            let count = Int(hw_pids(&pids, Int32(capacity), ownUID))
            guard count > 0, count <= capacity else { return (last, false) }
            last = Set(pids.prefix(count).filter { $0 > 1 && $0 != getpid() })
            if count < capacity { return (last, true) }
            capacity = min(131072, capacity * 2)
        }
        return (last, false)
    }

    mutating func census(projects: [ProcessProject], now: TimeInterval, refresh: Set<Int32>,
                         priorities: [ProcessInstanceID]) -> Census {
        let matcher = DirectoryMatcher(projects)
        let paths = Dictionary(matcher.projects.map { ($0.id, $0.path) }, uniquingKeysWith: { a, _ in a })
        if roots != paths { invalidate(); roots = paths; canonical = matcher.canonicalized() }
        // The full list protects against false exits after a credential change. The user list
        // avoids BSD metadata requests for other accounts. Always verify all three user IDs.
        let (listed, complete) = capable ? list(ownUID: false) : ([], false)
        let (eligible, ownComplete) = capable ? list(ownUID: true) : ([], false)
        var census = Census(rows: [], listed: listed.union(eligible), complete: complete && ownComplete,
                            unavailable: listed.isEmpty || (!ownComplete && eligible.isEmpty))
        var candidates: [HWProcess] = []
        for pid in eligible.sorted() {
            var info = HWProcess()
            let status = hw_process(pid, &info)
            if status < 0 { census.unknown.insert(pid) }
            if status == 1 { candidates.append(info) }
        }
        if candidates.count > 2048 {
            census.complete = false
            let important = Set(priorities.prefix(1536))
            var selected: [HWProcess] = [], remaining: [HWProcess] = []
            for info in candidates {
                if important.contains(instance(info)) { selected.append(info) }
                else { remaining.append(info) }
            }
            for _ in selected.count..<2048 {
                cursor %= remaining.count
                selected.append(remaining[cursor])
                cursor += 1
            }
            candidates = selected
        }
        var seen: Set<ProcessInstanceID> = []
        for info in candidates {
            if let row = read(info, matcher: canonical, now: now, refresh: refresh.contains(info.pid)) {
                census.rows.append(row)
                seen.insert(row.id)
            } else {
                var copy = info
                if !["highwater", "highwaterapp", "highwaterhelper"].contains(string(&copy.name).lowercased()) {
                    census.unknown.insert(info.pid)
                }
            }
        }
        cache = cache.filter { seen.contains($0.key) }
        return census
    }

    func folderLabel(_ identity: ProcessIdentity) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard valid(identity), hw_directory(identity.id.pid, &path, Int32(MAXPATHLEN)), valid(identity),
              let value = path.withUnsafeBufferPointer({ String(validatingCString: $0.baseAddress!) }),
              value != "/", value != NSHomeDirectory() else { return nil }
        let name = URL(fileURLWithPath: value).lastPathComponent
        return String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(80))
    }

    func resources(for identity: ProcessIdentity, socketsOnly: Bool = false) -> Resources? {
        guard valid(identity) else { return nil }
        var values = [HWResource](repeating: HWResource(), count: 256)
        var complete = false
        let count = hw_resources(identity.id.pid, &values, 256, &complete, socketsOnly)
        guard count >= 0, valid(identity) else { return nil }
        var resources = Resources(complete: complete)
        for value in values.prefix(Int(count)) {
            if value.port != 0 { resources.ports.insert(value.port) }
            else { resources.files[FileID(device: value.device, inode: value.inode)] = value.bytes }
        }
        return resources
    }
}
