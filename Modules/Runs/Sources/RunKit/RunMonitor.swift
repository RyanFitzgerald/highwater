import Foundation

public final class RunMonitor: @unchecked Sendable {
    let lock = NSLock()
    let system: RunSystem
    private(set) var records: [Record] = []
    private(set) var projects: [RunProject] = []
    private(set) var readings = [String: DiskReading]()
    var agentClients = [String: AgentClient]()
    private var lastTick: TimeInterval?

    public convenience init() { self.init(system: .live) }
    init(system: RunSystem) { self.system = system }

    public func setProjects(_ projects: [RunProject]) {
        lock.withLock {
            let next = projects.filter { !$0.id.isEmpty && $0.path.hasPrefix("/") }
            let kept = Set(self.projects.filter { old in
                next.contains { $0.id == old.id && $0.path == old.path }
            }.map(\.id))
            records.removeAll { !kept.contains($0.projectID) }
            readings = readings.filter { kept.contains($0.key) }
            self.projects = next.sorted { $0.path.count > $1.path.count }
        }
    }

    func project(at path: String) -> String? {
        projects.first { $0.path == "/" || path == $0.path || path.hasPrefix($0.path + "/") }?.id
    }

    public var summaries: [RunSummary] {
        lock.withLock {
            let now = system.uptime()
            let date = Date()
            return records.reversed().map { $0.summary(at: date, now: now) }
        }
    }

    public var hasActiveRuns: Bool { lock.withLock { records.contains { $0.active } } }

    public var registrations: [RunRegistration] {
        lock.withLock {
            records.filter { $0.state == .running }.map {
                RunRegistration(identity: $0.root, projectID: $0.projectID, runID: $0.id)
            }
        }
    }

    public var membership: [RunIdentity: String] {
        lock.withLock {
            let now = system.uptime()
            var result = [RunIdentity: String]()
            for record in records {
                for (key, item) in record.members where item.fresh(now) && !item.ambiguous {
                    result[key] = record.projectID
                }
            }
            return result
        }
    }

    @discardableResult
    func register(peer: VerifiedProcess, memory: Int64?, disk: Int64?, at: Date, bindingProof: UUID? = nil) -> String? {
        lock.withLock {
            guard let cwd = peer.directory, let projectID = project(at: cwd),
                  peer.identity.pid > 1, peer.identity.pid != getpid(),
                  memory.map({ $0 > 0 }) ?? true, disk.map({ $0 > 0 }) ?? true,
                  !records.contains(where: { $0.root == peer.identity }),
                  records.filter({ $0.active }).count < 256 else { return nil }
            let record = Record(peer: peer, projectID: projectID, memory: memory, disk: disk,
                                at: at, baseline: readings[projectID])
            record.bindingProof = bindingProof
            for other in records {
                other.members.removeValue(forKey: peer.identity)
                if other.projectID == projectID && other.ended == nil {
                    other.overlaps.append(RunOverlap(runID: record.id, startedAt: at, endedAt: nil))
                    record.overlaps.append(RunOverlap(runID: other.id, startedAt: at, endedAt: nil))
                }
            }
            records.append(record)
            prune(at: at)
            return record.id
        }
    }

    func cancelPending(_ id: String) {
        lock.withLock {
            if let index = records.firstIndex(where: { $0.id == id && $0.state == .pending }) {
                records.remove(at: index)
                for record in records { record.overlaps.removeAll { $0.runID == id } }
            }
        }
    }

    public func observeDisk(projectID: String, bytes: Int64?, epoch: String, at: Date = Date()) {
        lock.withLock {
            guard projects.contains(where: { $0.id == projectID }) else { return }
            let sample = DiskReading(bytes: bytes.flatMap { $0 >= 0 ? $0 : nil }, epoch: epoch, at: at)
            readings[projectID] = sample
            let now = system.uptime()
            for record in records where record.projectID == projectID {
                record.measureDisk(sample, now: now)
            }
        }
    }

    public func observeOutbound(runID: String, totalBytes: Int64?) {
        lock.withLock {
            records.first { $0.id == runID && $0.state == .running }?.outbound =
                totalBytes.flatMap { $0 >= 0 ? $0 : nil }
        }
    }

    public func keepRunning(runID: String) {
        lock.withLock {
            guard let record = records.first(where: { $0.id == runID }), record.survivorAlert else { return }
            record.acknowledged = true
            record.survivorAlert = false
        }
    }

    public func clearHistory() {
        lock.withLock {
            records.removeAll { !$0.active }
            for record in records { record.outbound = nil }
            let retained = Set(records.map(\.id))
            for record in records { record.overlaps.removeAll { !retained.contains($0.runID) } }
        }
    }

    private func prune(at date: Date) {
        records.removeAll { !$0.active && date.timeIntervalSince($0.ended ?? date) > 14 * 86400 }
        while records.count > 1024, let index = records.firstIndex(where: { !$0.active }) {
            records.remove(at: index)
        }
        let retained = Set(records.map(\.id))
        for record in records { record.overlaps.removeAll { !retained.contains($0.runID) } }
    }

    public func gap() {
        lock.withLock {
            lastTick = nil
            for key in agentClients.keys { agentClients[key]?.runID = nil }
            for record in records { record.bindingProof = nil }
            let now = system.uptime()
            for record in records where record.active {
                record.memory.observe(nil, memory: true, now: now)
                record.disk.observe(nil, memory: false, now: now)
                record.absent = 0
                record.partial = true
                for key in record.members.keys {
                    record.members[key]?.invalidate()
                    record.members[key]?.absent = 0
                }
            }
        }
    }

    public func observe(_ samples: [RunProcess], complete: Bool, at: Date = Date(),
                        confirmedExits: [RunIdentity] = []) {
        lock.withLock {
            let now = system.uptime()
            let validInterval = lastTick.map { (0...25).contains(now - $0) } ?? true
            lastTick = now
            let active = records.filter(\.active)
            guard !active.isEmpty else { return }
            var byPID = [Int32: RunProcess]()
            var duplicates = Set<Int32>()
            for sample in samples where sample.identity.pid > 1 && sample.identity.pid != getpid() {
                let pid = sample.identity.pid
                if byPID.updateValue(sample, forKey: pid) != nil { duplicates.insert(pid) }
            }
            for pid in duplicates { byPID.removeValue(forKey: pid) }
            let complete = complete && duplicates.isEmpty
            let exits = Set(confirmedExits)
            var roots = [RunIdentity: Record]()
            var known = [RunIdentity: Record]()
            var images = [RunIdentity: VerifiedProcess]()
            var missing = Set<RunIdentity>()
            if complete {
                // A complete PID list can still contain a process with a denied metadata read.
                // Do not turn a failed lookup or a still living PID into an exit.
                for record in active {
                    var ids = Set(record.members.keys)
                    if record.ended == nil { ids.insert(record.root) }
                    for key in ids where byPID[key.pid] == nil && !exits.contains(key) {
                        if case .exited = system.inspect(key.pid, false) { missing.insert(key) }
                    }
                }
            }
            for record in active {
                let key = record.root
                if record.ended == nil {
                    roots[key] = record
                    let sample = byPID[key.pid]
                    if exits.contains(key) || (sample != nil && sample?.identity != key) {
                        finish(record, at: at, now: now)
                    } else if sample?.identity == key {
                        record.absent = 0
                        if case .verified(let peer) = system.inspect(key.pid, false), peer.identity == key {
                            images[key] = peer
                            if record.state == .pending && peer.image != record.helperImage
                                && sample?.name.lowercased() != "highwater"
                                && (sample?.executableID.map { peer.image.hasPrefix($0 + ".") } ?? true) {
                                record.state = .running
                            }
                        }
                    } else if missing.contains(key) {
                        record.absent += 1
                        if record.absent >= 2 { finish(record, at: at, now: now) }
                    } else {
                        record.absent = 0
                    }
                }
                for (key, _) in record.members {
                    let current = byPID[key.pid]?.identity
                    if exits.contains(key) || (current != nil && current != key) {
                        record.members.removeValue(forKey: key)
                    } else if current == nil {
                        var member = record.members[key]!
                        member.invalidate()
                        member.absent = missing.contains(key) ? member.absent + 1 : 0
                        if member.absent >= 2 { record.members.removeValue(forKey: key) }
                        else { record.members[key] = member }
                    } else {
                        known[key] = record
                    }
                }
            }

            for sample in byPID.values {
                let key = sample.identity
                guard !exits.contains(key),
                      let record = owner(of: sample, graph: byPID, roots: roots, known: known),
                      record.state == .running || (record.state == .ended && known[key] === record) else { continue }
                if let old = known[key], old !== record { old.members.removeValue(forKey: key) }
                var image = images[key]
                if image == nil, key != record.root,
                   case .verified(let peer) = system.inspect(key.pid, false), peer.identity == key {
                    image = peer
                }
                update(record, sample: sample, image: image, at: at, now: now,
                       verified: complete && validInterval)
            }
            // Once the census loses a binding, a later sample must not restore it.
            for (id, client) in agentClients {
                guard let run = client.runID else { continue }
                let helper = client.peer.identity
                if exits.contains(helper) || byPID[helper.pid].map({ $0.identity != helper }) == true {
                    agentClients[id] = nil
                    continue
                }
                guard let key = client.rootIdentity, let record = roots[key], record.id == run else {
                    agentClients[id]?.runID = nil
                    continue
                }
                if record.state == .pending { continue }
                guard let root = record.members[record.root], root.current, root.eligible,
                      root.image == client.rootImage, record.members[helper]?.ambiguous != true
                else {
                    agentClients[id]?.runID = nil
                    continue
                }
            }
            for record in active {
                if record.state == .running && record.members[record.root]?.current != true {
                    record.partial = true
                    record.currentBytes = nil
                    record.memory.observe(nil, memory: true, now: now)
                } else {
                    record.measureMemory(complete: complete, now: now)
                }
            }
        }
    }

    // Only identities observed in the current census can form an ancestry edge.
    private func owner(of sample: RunProcess, graph: [Int32: RunProcess],
                       roots: [RunIdentity: Record], known: [RunIdentity: Record]) -> Record? {
        if let root = roots[sample.identity] { return root }
        if let old = known[sample.identity], old.state == .ended { return old }
        var seen: Set<Int32> = [sample.identity.pid]
        var child = sample
        var fallback = known[sample.identity]
        for _ in 0..<32 {
            guard let parent = graph[child.parentPID], seen.insert(child.parentPID).inserted,
                  parent.identity.precedes(child.identity) else { break }
            if let root = roots[parent.identity] { return root.state == .running ? root : fallback }
            if parent.shared || parent.protected { break }
            if fallback == nil, let record = known[parent.identity], record.state == .running {
                fallback = record
            }
            child = parent
        }
        return fallback
    }

    private func update(_ record: Record, sample: RunProcess, image: VerifiedProcess?,
                        at: Date, now: TimeInterval, verified: Bool) {
        let key = sample.identity
        let old = record.members[key]
        let root = key == record.root
        let ambiguous = sample.manual || (!root && (sample.shared || sample.protected ||
            sample.projectID.map { $0 != record.projectID } == true))
        let matched = image != nil && image?.parentPID == sample.parentPID
            && (sample.executableID.map { image?.image.hasPrefix($0 + ".") == true } ?? true)
        let continuous = verified && matched && (root || old?.continuous != false)
        let eligible = continuous && !ambiguous && !sample.shared && !sample.protected
            && image?.restricted == false && (sample.projectID == nil || sample.projectID == record.projectID)
        let parent = sample.parentPID > 1 ? sample.parentPID : old?.lastParent ?? sample.parentPID
        var member = Member(sample: sample, image: image?.image, lastSeen: at, uptime: now,
                            lastParent: parent, continuous: continuous, eligible: eligible, ambiguous: ambiguous)
        if let old, old.fresh(now), old.eligible, eligible, old.image == member.image,
           old.sample.parentPID == sample.parentPID, old.sample.name == sample.name,
           old.sample.projectID == sample.projectID {
            member.token = old.token
            member.checkingExit = old.checkingExit
            member.forceDirectory = old.forceDirectory
        }
        if old == nil { record.observed += 1 }
        record.members[key] = member
    }

    private func finish(_ record: Record, at date: Date, now: TimeInterval) {
        record.state = record.state == .pending ? .unsampled : .ended
        record.ended = date
        record.endedUptime = now
        record.currentBytes = nil
        record.members.removeValue(forKey: record.root)
        // Reviewing a running session does not authorize a later cleanup.
        for key in record.members.keys {
            record.members[key]?.invalidateStop()
        }
        for other in records where other.projectID == record.projectID {
            for i in other.overlaps.indices {
                let overlap = other.overlaps[i]
                if overlap.endedAt == nil && (other === record || overlap.runID == record.id) {
                    other.overlaps[i] = RunOverlap(runID: overlap.runID, startedAt: overlap.startedAt, endedAt: date)
                }
            }
        }
    }
}
