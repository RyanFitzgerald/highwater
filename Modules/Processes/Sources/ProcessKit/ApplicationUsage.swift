import Foundation

/// A running app supplied by the window server. This is separate from project
/// ownership and never grants permission to send a signal.
public struct ApplicationRoot: Sendable, Hashable {
    public let pid: Int32
    public let identifier: String
    public let name: String
    public let launchDate: Date?

    public init(pid: Int32, identifier: String, name: String, launchDate: Date? = nil) {
        self.pid = pid
        self.identifier = identifier
        self.name = name
        self.launchDate = launchDate
    }
}

public struct AppMember: Sendable, Identifiable {
    public let id: ProcessInstanceID
    public let name: String
    public let agent: String?
    public let agentRoot: ProcessInstanceID?
    public let terminal: UInt32?
    public let project: String?
    public let bytes: Int64?
    public let cpu: Double?
    public let host: String
    public let viaTerminal: Bool

    public init(id: ProcessInstanceID, name: String, agent: String?, terminal: UInt32?,
                project: String?, bytes: Int64?, cpu: Double?, host: String, viaTerminal: Bool,
                agentRoot: ProcessInstanceID? = nil) {
        self.id = id
        self.name = name
        self.agent = agent
        self.agentRoot = agentRoot
        self.terminal = terminal
        self.project = project
        self.bytes = bytes
        self.cpu = cpu
        self.host = host
        self.viaTerminal = viaTerminal
    }
}

/// A view of one live agent process and its workers. Membership grants no permissions.
public struct AgentSessionUsage: Identifiable, Sendable {
    public let id: ProcessInstanceID
    public let name: String
    public let host: String
    public let members: [AppMember]
    public let total: ResourceTotal
    public let runID: String?
    public let executableID: String?

    public init(id: ProcessInstanceID, name: String, host: String, members: [AppMember],
                runID: String?, executableID: String?) {
        self.id = id
        self.name = name
        self.host = host
        self.members = members
        total = ResourceTotal(members)
        self.runID = runID
        self.executableID = executableID
    }
}

public struct ResourceTotal: Sendable {
    public let bytes: Int64?
    public let cpu: Double?
    public let partial: Bool
    public let count: Int
    public init(_ members: [AppMember]) {
        let memory = members.compactMap(\.bytes)
        let cpuValues = members.compactMap(\.cpu)
        count = members.count
        bytes = memory.isEmpty ? nil : memory.byteSum()
        cpu = cpuValues.isEmpty ? nil : cpuValues.reduce(0, +)
        partial = memory.count < count || cpuValues.count < count
    }
}

public struct AppUsage: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let pid: Int32?
    public let members: [AppMember]
    public let total: ResourceTotal
    public let application: ResourceTotal
    public let agents: ResourceTotal
    public let terminals: ResourceTotal
    public let terminalCount: Int

    public init(id: String, name: String, pid: Int32?, members: [AppMember]) {
        self.id = id
        self.name = name
        self.pid = pid
        self.members = members.sorted { ($0.bytes ?? -1) > ($1.bytes ?? -1) }
        total = ResourceTotal(members)
        application = ResourceTotal(members.filter { $0.agent == nil && $0.terminal == nil })
        terminals = ResourceTotal(members.filter { $0.agent == nil && $0.terminal != nil })
        agents = ResourceTotal(members.filter { $0.agent != nil })
        terminalCount = Set(members.compactMap(\.terminal)).count
    }
}

public struct ApplicationUsage: Sendable {
    public let apps: [AppUsage]
    public let agents: [AppUsage]
    public let sessions: [AgentSessionUsage]
    public static let orca = "com.stablyai.orca"

    public init(apps: [AppUsage] = []) {
        self.init(apps: apps, byPID: [:])
    }

    private init(apps: [AppUsage], byPID: [Int32: ProcessSample]) {
        self.apps = apps.sorted(by: Self.larger)
        // This is a second view of the same members. Never add it to the host totals.
        let grouped = Dictionary(grouping: apps.flatMap(\.members).filter { $0.agent != nil }, by: { $0.agent! })
        agents = grouped.map { name, members in
            AppUsage(id: "agent:" + name, name: name, pid: nil, members: members)
        }.sorted(by: Self.larger)

        var byRoot = [ProcessInstanceID: [AppMember]]()
        for agent in agents {
            for member in agent.members {
                if let root = member.agentRoot { byRoot[root, default: []].append(member) }
            }
        }
        // A worker can inherit a run ID even after its registered parent exits.
        var registrations = [String: Int]()
        for sample in byPID.values where sample.evidence == .registered {
            if let run = sample.runID { registrations[run, default: 0] += 1 }
        }
        func verifiedRun(_ root: ProcessSample?, members: [AppMember]) -> String? {
            guard root?.evidence == .registered, let run = root?.runID,
                  !run.isEmpty, registrations[run] == 1 else { return nil }
            for member in members {
                if let other = byPID[member.id.pid]?.runID, other != run { return nil }
            }
            return run
        }
        sessions = byRoot.compactMap { id, members -> AgentSessionUsage? in
            guard let root = members.first(where: { $0.id == id }), let name = root.agent else { return nil }
            let sample = byPID[id.pid]
            return AgentSessionUsage(id: id, name: name, host: root.host, members: members,
                                     runID: verifiedRun(sample, members: members), executableID: sample?.executableID)
        }.sorted {
            $0.total.bytes == $1.total.bytes ? $0.id.pid < $1.id.pid : ($0.total.bytes ?? -1) > ($1.total.bytes ?? -1)
        }
    }

    private static func larger(_ a: AppUsage, _ b: AppUsage) -> Bool {
        a.total.bytes == b.total.bytes ? a.id < b.id : (a.total.bytes ?? -1) > (b.total.bytes ?? -1)
    }

    private static let tools = ["claude": "Claude Code", "claude-code": "Claude Code",
        "codex": "Codex", "codex-aarch64-apple-darwin": "Codex", "codex-x86_64-apple-darwin": "Codex",
        "gemini": "Gemini CLI", "opencode": "OpenCode", "aider": "Aider", "cursor-agent": "Cursor Agent"]

    private static let wrappers = ["codex-aarch64-apple-darwin": "codex",
                                   "codex-x86_64-apple-darwin": "codex", "claude-code": "claude"]

    public init(samples: [ProcessSample], roots: [ApplicationRoot]) {
        var ambiguousPIDs = Set<Int32>()
        let byPID = Dictionary(samples.map { ($0.id.pid, $0) }, uniquingKeysWith: { first, _ in
            ambiguousPIDs.insert(first.id.pid)
            return first
        })
        var hosts = [Int32: ApplicationRoot]()
        for root in roots {
            guard let sample = byPID[root.pid], !root.identifier.isEmpty else { continue }
            if let date = root.launchDate, sample.id.started > date.timeIntervalSince1970 + 1 { continue }
            hosts[root.pid] = root
        }
        let orca = hosts.values.first { $0.identifier == Self.orca }
            ?? ApplicationRoot(pid: 0, identifier: Self.orca, name: "Orca")
        for sample in samples where sample.identity.detachedOrcaHost { hosts[sample.id.pid] = orca }

        // Stop at app boundaries. A tty match can span a root-owned login process.
        // Only use a device if all visible masters agree on the host.
        func lineage(_ row: ProcessSample) -> (chain: [ProcessSample], cyclic: Bool) {
            var chain = [row]
            var seen: Set<Int32> = [row.id.pid]
            var cursor = row
            while chain.count < 32, hosts[cursor.id.pid] == nil,
                  let parent = byPID[cursor.parentPID], parent.id.canParent(cursor.id),
                  parent.realUID == row.realUID, parent.effectiveUID == row.effectiveUID,
                  seen.insert(parent.id.pid).inserted {
                chain.append(parent)
                cursor = parent
            }
            return (chain, hosts[cursor.id.pid] == nil && seen.contains(cursor.parentPID))
        }
        var devices = [UInt32: ApplicationRoot]()
        var conflicts = Set<UInt32>()
        for sample in samples where !sample.identity.hostedDevices.isEmpty {
            guard let last = lineage(sample).chain.last, let host = hosts[last.id.pid] else { continue }
            for device in sample.identity.hostedDevices {
                if let previous = devices[device], previous.identifier != host.identifier { conflicts.insert(device) }
                devices[device] = host
            }
        }
        // Collapse a direct launcher/native pair only if there is one candidate.
        // A second launch of the same executable is a separate session.
        var nativeChildren = [Int32: Int]()
        for sample in byPID.values where Self.wrappers[sample.name] != nil {
            nativeChildren[sample.parentPID, default: 0] += 1
        }
        func sessionRoot(_ chain: [ProcessSample], at index: Int) -> ProcessInstanceID? {
            let tool = chain[index]
            guard ambiguousPIDs.isEmpty || !chain[...index].contains(where: { ambiguousPIDs.contains($0.id.pid) })
            else { return nil }
            guard let wrapper = Self.wrappers[tool.name], nativeChildren[tool.parentPID] == 1,
                  tool.evidence != .registered, tool.evidence != .ambiguous,
                  index + 1 < chain.count, hosts[tool.parentPID] == nil,
                  !ambiguousPIDs.contains(tool.parentPID), chain[index + 1].name == wrapper
            else { return tool.id }
            return chain[index + 1].id
        }
        var members = [String: [AppMember]]()
        var names = [String: ApplicationRoot]()
        for sample in byPID.values {
            let (chain, cyclic) = lineage(sample)
            let root = chain.last.flatMap { hosts[$0.id.pid] }
            let terminal = chain.lazy.compactMap { $0.identity.terminal }.first
            let terminalHost = terminal.flatMap { conflicts.contains($0) ? nil : devices[$0] }
            let index = chain.firstIndex { hosts[$0.id.pid] == nil && Self.tools[$0.name] != nil }
            let agent = index.flatMap { Self.tools[chain[$0].name] }
            let agentRoot = cyclic ? nil : index.flatMap { sessionRoot(chain, at: $0) }
            let host: ApplicationRoot
            if let app = root ?? terminalHost { host = app }
            else if let agent { host = ApplicationRoot(pid: 0, identifier: "cli:" + agent, name: agent) }
            else if terminal != nil { host = ApplicationRoot(pid: 0, identifier: "other:terminals", name: "Other terminals") }
            else { continue }
            names[host.identifier] = host
            members[host.identifier, default: []].append(AppMember(
                id: sample.id, name: sample.name, agent: agent, terminal: terminal,
                project: sample.projectID, bytes: sample.footprintBytes, cpu: sample.cpuPercent,
                host: host.name, viaTerminal: root == nil && terminalHost != nil, agentRoot: agentRoot))
        }
        self.init(apps: members.compactMap { id, group in
            guard let host = names[id] else { return nil }
            return AppUsage(id: id, name: host.name, pid: host.pid > 0 ? host.pid : nil, members: group)
        }, byPID: byPID)
    }
}
