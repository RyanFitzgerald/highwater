import Foundation

private struct WorkerHistory {
    var trend = Trend()
    var cpu = CPUWindow()
    var counter: Counter?
}

struct Engine {
    private var ownership = Ownership()
    private var corrections: [ProcessInstanceID: String] = [:]
    private var tracked: [ProcessInstanceID: Int] = [:]
    private var lastProject: [ProcessInstanceID: String] = [:]
    private var previous: [ProcessInstanceID: ProcessSample] = [:]
    private var workers: [ProcessInstanceID: WorkerHistory] = [:]
    private var projects: [String: ProjectHistory] = [:]
    private var paths: [String: String] = [:]
    private var last: TimeInterval?
    private var lastDate: Date?
    private var lastComplete = false
    private var epoch: UInt64 = 0
    private var largest: [ProcessInstanceID] = []

    var priorities: [ProcessInstanceID] {
        previous.values.filter { $0.runID != nil }.map(\.id) + largest
    }

    var conflicts: Set<Int32> {
        Set(previous.values.filter { $0.evidence == .ambiguous }.map { $0.id.pid })
    }

    mutating func correct(_ id: ProcessInstanceID, projectID: String?) {
        guard previous[id] != nil, projectID.map({ paths[$0] != nil }) ?? true else { return }
        corrections[id] = projectID
    }

    mutating func reset() {
        epoch &+= 1
        workers.removeAll()
        projects.removeAll()
        last = nil
        lastDate = nil
        lastComplete = false
    }

    private mutating func exits(_ census: Census) -> [ProcessInstanceID] {
        let seen = Set(census.rows.map(\.id))
        let seenPIDs = Set(census.rows.map { $0.id.pid })
        var exited: [ProcessInstanceID] = []
        for id in tracked.keys where !seen.contains(id) {
            if census.complete && (!census.listed.contains(id.pid) || seenPIDs.contains(id.pid)) {
                if tracked[id] == 1 {
                    exited.append(id)
                    tracked[id] = nil
                } else { tracked[id] = 1 }
            } else { tracked[id] = 0 }
        }
        for id in seen { tracked[id] = 0 }
        if tracked.count > 8192 {
            // Forget old unknown identities without reporting an exit.
            tracked = tracked.filter { seen.contains($0.key) || corrections[$0.key] != nil }
        }
        return exited
    }

    mutating func update(_ census: Census, scopes: [ProcessProject], registrations: [ProcessRegistration] = [],
                         date: Date, now: TimeInterval, swap: (Int64?, Int64?) = (nil, nil),
                         cpuAlerts: Bool = false, limits: ProcessLimits = .init(),
                         descriptors: (ProcessIdentity) -> Resources? = { _ in nil }) -> ProcessSnapshot {
        if let last, let lastDate {
            let elapsed = now - last
            if elapsed <= 0 || elapsed > 25 || abs(date.timeIntervalSince(lastDate) - elapsed) > 2 {
                reset()
            }
        }
        var selected: Set<String> = []
        let scopes = scopes.filter { !$0.id.isEmpty && !$0.path.isEmpty && selected.insert($0.id).inserted }
        let newPaths = Dictionary(uniqueKeysWithValues: scopes.map { ($0.id, $0.path) })
        let changed = Set(newPaths.keys.filter { paths[$0] != newPaths[$0] })
        paths = newPaths
        projects = projects.filter { selected.contains($0.key) && !changed.contains($0.key) }
        let confirmed = exits(census)
        corrections = corrections.filter { tracked[$0.key] != nil && selected.contains($0.value) && !changed.contains($0.value) }
        let owners = ownership.resolve(census.rows, projects: selected, corrections: corrections,
                                       registrations: registrations, retained: Set(tracked.keys))
        var samples: [ProcessSample] = []
        var next: [ProcessInstanceID: WorkerHistory] = [:]
        var newIDs: Set<ProcessInstanceID> = []
        var resources: [ProcessInstanceID: Resources] = [:]
        var growth: [(ProcessInstanceID, Int64)] = []
        for row in census.rows {
            guard let owner = owners[row.id] else { continue }
            let old = previous[row.id]
            let identity = row.identity
            let stable = old != nil && identity.executableID != nil && old?.executableID == identity.executableID &&
                old?.projectID == owner.project && old?.evidence == owner.evidence &&
                old?.runID == owner.registration?.runID && !(owner.project.map(changed.contains) ?? false)
            var history = stable ? (workers.removeValue(forKey: row.id) ?? WorkerHistory()) : WorkerHistory()
            if let last {
                let cpu = CPUWindow.percent(previous: history.counter, current: row.cpu, elapsed: now - last)
                history.cpu.append(cpu, from: last, to: now)
            }
            history.counter = row.cpu
            history.trend.observe(row.bytes, at: now)
            next[row.id] = history
            if stable, let prior = old?.footprintBytes, let bytes = row.bytes, bytes > prior {
                growth.append((row.id, bytes - prior))
            }
            if old == nil, lastComplete, census.complete, let lastDate,
               row.id.started > lastDate.timeIntervalSince1970, row.id.started <= date.timeIntervalSince1970 {
                newIDs.insert(row.id)
            }
            if owner.project != nil { resources[row.id] = descriptors(identity) }
            let data = resources[row.id]
            let low = history.trend.lows, median = history.trend.medians
            samples.append(ProcessSample(
                identity: identity, projectID: owner.project, runID: owner.registration?.runID,
                evidence: owner.evidence, footprintBytes: row.bytes, cpuPercent: history.cpu.current,
                cpuFiveMinutePercent: history.cpu.average, fastGrowth: MemoryRules.fast(median, limits: limits),
                possibleLeak: MemoryRules.slow(low, limits: limits), minuteLows: low, halfMinuteMedians: median,
                listeningPorts: data?.ports.sorted() ?? [],
                deletedOpenBytes: data?.complete == true ? data?.files.values.byteSum() : nil,
                diskBytesWritten: row.diskBytesWritten,
                resourceCoverage: data == nil ? .unavailable : (data?.complete == true ? .live : .partial),
                coverage: row.bytes != nil && identity.executableID != nil && identity.directoryAvailable ? .live : .partial
            ))
        }
        let groups = Dictionary(grouping: samples, by: \.projectID)
        lastProject = lastProject.filter { tracked[$0.key] != nil && selected.contains($0.value) }
        for sample in samples { lastProject[sample.id] = sample.projectID }
        let missing = Set(lastProject.compactMap { next[$0.key] == nil ? $0.value : nil })
        let currentPIDs = Set(samples.map { $0.id.pid })
        let hidden = tracked.keys.contains { census.listed.contains($0.pid) && !currentPIDs.contains($0.pid) }
        let registrationHidden = registrations.contains {
            census.listed.contains($0.id.pid) && !currentPIDs.contains($0.id.pid)
        }
        var totals: [ProjectSample] = []
        for scope in scopes {
            totals.append(projects[scope.id, default: ProjectHistory()].update(
                project: scope, members: groups[scope.id] ?? [], previous: previous, newIDs: newIDs,
                resources: resources, now: now, last: last,
                complete: census.complete, limited: census.unavailable || missing.contains(scope.id),
                cpuAlerts: cpuAlerts, limits: limits
            ))
        }
        workers = next
        previous = Dictionary(uniqueKeysWithValues: samples.map { ($0.id, $0) })
        last = now
        lastDate = date
        lastComplete = census.complete
        if samples.count >= 1536 {
            largest = growth.sorted { $0.1 > $1.1 }.prefix(512).map(\.0)
                + samples.sorted { ($0.footprintBytes ?? 0) > ($1.footprintBytes ?? 0) }.prefix(1024).map(\.id)
        } else { largest = [] }
        let partial = !census.complete || hidden || registrationHidden || !census.unknown.isEmpty || samples.contains { $0.coverage == .partial }
        return ProcessSnapshot(observedAt: date, uptime: now, epoch: epoch,
                               coverage: census.unavailable ? .unavailable : (partial ? .partial : .live),
                               censusComplete: census.complete && !hidden && !registrationHidden, processes: samples,
                               projects: totals, confirmedExits: confirmed, swapUsedBytes: swap.0,
                               swapTotalBytes: swap.1, duplicateServers: duplicateServers(samples))
    }
}
