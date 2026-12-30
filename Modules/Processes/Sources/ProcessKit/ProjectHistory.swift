import Foundation

private struct Birth {
    let time: TimeInterval
    let parent: Int32
}

struct ProjectHistory {
    private var births: [ProcessInstanceID: Birth] = [:]
    private var cpu = CPUWindow()
    private var lastBudget: Int64?
    private var above = false
    private var wasValid = false
    private var hadCensus = false

    mutating func update(project: ProcessProject, members: [ProcessSample],
                         previous: [ProcessInstanceID: ProcessSample], newIDs: Set<ProcessInstanceID>,
                         resources: [ProcessInstanceID: Resources], now: TimeInterval, last: TimeInterval?,
                         complete: Bool, limited: Bool, cpuAlerts: Bool, limits: ProcessLimits) -> ProjectSample {
        let measured = members.compactMap(\.footprintBytes)
        let total = measured.byteSum()
        let eligible = members.filter { $0.evidence.budgetEligible }.compactMap(\.footprintBytes).byteSum()
        let likely = members.filter { $0.evidence == .likely }.compactMap(\.footprintBytes).byteSum()
        let valid = complete && !limited && measured.count == members.count && total != nil && eligible != nil
        let continuity = valid && wasValid
        let budget = project.memoryBudgetBytes
        let exceeds = valid && (budget.map { (eligible ?? 0) > $0 } ?? false)
        let budgetExceeded = continuity && exceeds && above && budget == lastBudget
        lastBudget = budget
        above = exceeds

        var files: [FileID: Int64] = [:]
        var resourcesComplete = true
        var deltas: [Int64] = []
        var newBytes: [Int64] = []
        var currentCPU = 0.0
        var cpuValid = continuity
        var alive = 0
        let censusContinues = hadCensus && complete
        hadCensus = complete
        if !censusContinues { births.removeAll() }
        births = births.filter { now - $0.value.time < 60 }
        for member in members {
            if let data = resources[member.id] {
                resourcesComplete = resourcesComplete && data.complete
                files.merge(data.files, uniquingKeysWith: max)
            } else { resourcesComplete = false }

            if newIDs.contains(member.id), censusContinues {
                births[member.id] = Birth(time: now, parent: member.parentPID)
                if let bytes = member.footprintBytes { newBytes.append(bytes) }
            } else if let old = previous[member.id], old.projectID == member.projectID,
                      old.evidence == member.evidence, old.executableID == member.executableID,
                      let before = old.footprintBytes, let bytes = member.footprintBytes {
                deltas.append(bytes - before)
            }
            if births[member.id] != nil { alive += 1 }
            if let percent = member.cpuPercent { currentCPU += percent }
            else { cpuValid = false }
        }
        // Bound the one-minute birth log even under a very high process creation rate.
        if births.count > 8192 {
            births = Dictionary(uniqueKeysWithValues: births.sorted { $0.value.time > $1.value.time }
                .prefix(8192).map { ($0.key, $0.value) })
            alive = members.filter { births[$0.id] != nil }.count
        }
        let parents = Dictionary(grouping: births.values.filter { $0.parent > 1 }, by: \.parent)
        let busiest = parents.max {
            $0.value.count == $1.value.count ? $0.key > $1.key : $0.value.count < $1.value.count
        }?.key
        cpu.append(cpuValid ? currentCPU : nil, from: last, to: now)
        let average = cpu.average
        wasValid = valid
        let known = !measured.isEmpty || valid
        return ProjectSample(
            projectID: project.id, footprintBytes: known ? total : nil, likelyBytes: likely ?? 0,
            budgetEligibleBytes: known ? eligible : nil, budgetExceeded: budgetExceeded,
            cpuPercent: cpu.current, cpuFiveMinutePercent: average,
            highCPU: cpuAlerts && (average.map { $0 >= limits.cpuPercent } ?? false),
            newWorkerCount: births.count, survivingWorkerCount: alive, busiestParentPID: busiest,
            workerBurst: censusContinues && births.count >= limits.newWorkers && alive >= limits.survivingWorkers,
            continuingGrowthBytes: continuity ? deltas.byteSum() : nil,
            newWorkerBytes: continuity ? newBytes.byteSum() : nil,
            deletedOpenBytes: resourcesComplete && valid ? files.values.byteSum() : nil,
            resourceCoverage: resourcesComplete && valid ? .live : .partial,
            coverage: valid ? .live : .partial
        )
    }
}

private struct ServerKey: Hashable {
    let project: String
    let image: String
}

func duplicateServers(_ rows: [ProcessSample]) -> [DuplicateServer] {
    var groups: [ServerKey: [ProcessSample]] = [:]
    for row in rows where !row.listeningPorts.isEmpty && row.evidence.budgetEligible {
        guard let project = row.projectID, let image = row.executableID else { continue }
        groups[ServerKey(project: project, image: image), default: []].append(row)
    }
    return groups.compactMap { key, group -> DuplicateServer? in
        let ports = Set(group.flatMap(\.listeningPorts))
        guard group.count > 1, ports.count > 1,
              Set(group.map(\.listeningPorts)).count > 1 else { return nil }
        return DuplicateServer(projectID: key.project, name: group[0].name,
                               instances: group.map(\.id), ports: ports.sorted())
    }.sorted { ($0.projectID, $0.name, $0.ports[0]) < ($1.projectID, $1.name, $1.ports[0]) }
}
