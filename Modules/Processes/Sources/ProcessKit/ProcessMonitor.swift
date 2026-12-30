import Foundation

/// All state and blocking native calls are confined to the serial utility queue.
public final class ProcessMonitor: @unchecked Sendable {
    public let sessionID: UUID
    private let queue = DispatchQueue(label: "Highwater.process-monitor", qos: .utility)
    private var native: Native?
    private var engine = Engine()

    public init(sessionID: UUID = UUID()) { self.sessionID = sessionID }

    private func perform<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { result in
            queue.async { result.resume(returning: work()) }
        }
    }

    public func inspect(pid: Int32, projects: [ProcessProject]) async -> ProcessIdentity? {
        await perform { [self] in
            if native == nil { native = Native(session: sessionID) }
            return native?.inspect(pid, projects: projects)
        }
    }

    public func sample(projects: [ProcessProject], registrations: [ProcessRegistration] = [],
                       refresh: Set<Int32> = [], cpuAlerts: Bool = false,
                       limits: ProcessLimits = .init()) async -> ProcessSnapshot {
        await perform { [self] in
            let date = Date(), now = ProcessInfo.processInfo.systemUptime
            var adapter = native ?? Native(session: sessionID)
            let census = adapter.census(projects: projects, now: now, refresh: refresh.union(engine.conflicts),
                                        priorities: registrations.map(\.id) + engine.priorities)
            native = adapter
            return engine.update(census, scopes: projects, registrations: registrations, date: date, now: now,
                                 swap: Native.swap(), cpuAlerts: cpuAlerts, limits: limits,
                                 descriptors: { adapter.resources(for: $0) })
        }
    }

    /// Additional local listeners are inspected only when requested by the Processes view.
    public func listeners(_ workers: [ProcessIdentity]) async -> [ProcessInstanceID: [UInt16]] {
        await perform { [self] in
            guard let native else { return [:] }
            var ports = [ProcessInstanceID: [UInt16]]()
            for identity in workers.prefix(2048) where identity.id.sessionID == sessionID {
                if let info = native.resources(for: identity, socketsOnly: true), !info.ports.isEmpty {
                    ports[identity.id] = info.ports.sorted()
                }
            }
            return ports
        }
    }

    /// Scope folder names to the expanded app. Do not store these in process history.
    public func folderLabels(_ workers: [ProcessIdentity]) async -> [ProcessInstanceID: String] {
        await perform { [self] in
            guard let native else { return [:] }
            var results = [ProcessInstanceID: String]()
            for identity in workers.prefix(128) where identity.id.sessionID == sessionID {
                results[identity.id] = native.folderLabel(identity)
            }
            return results
        }
    }

    public func correct(_ id: ProcessInstanceID, projectID: String?) async {
        await perform { [self] in engine.correct(id, projectID: projectID) }
    }

    public func resetContinuity() async {
        await perform { [self] in engine.reset(); native?.invalidate() }
    }
}
