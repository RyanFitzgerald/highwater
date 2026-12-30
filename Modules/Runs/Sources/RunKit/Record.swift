import Foundation

struct DiskReading {
    let bytes: Int64?
    let epoch: String
    let at: Date
}

struct Budget {
    let limit: Int64?
    var pending = false
    var open = false
    var recovery: TimeInterval?
    var last: TimeInterval?

    mutating func observe(_ bytes: Int64?, memory: Bool, now: TimeInterval) {
        guard let limit else { return }
        if let last, now < last || (memory && now - last > 25) {
            pending = false
            recovery = nil
        }
        last = now
        guard let bytes else {
            pending = false
            recovery = nil
            return
        }
        if memory ? bytes > limit : bytes >= limit {
            if !memory || pending { open = true }
            pending = true
            recovery = nil
        } else {
            pending = false
            // ceil(0.9 * limit) avoids overflow and floating point rounding.
            if open && bytes < limit - limit / 10 {
                recovery = recovery ?? now
                if now - (recovery ?? now) >= 60 { open = false }
            } else {
                recovery = nil
            }
        }
    }
}

struct Member {
    var sample: RunProcess
    var image: String?
    var lastSeen: Date
    var uptime: TimeInterval
    var lastParent: Int32
    var continuous: Bool
    var eligible: Bool
    var ambiguous: Bool
    var absent = 0
    var current = true
    var token = UUID()
    var checkingExit = false
    // Set only after a verified worker survives the full grace period.
    var forceDirectory: Int?

    mutating func invalidate() {
        current = false
        continuous = false
        invalidateStop()
    }

    mutating func invalidateStop() {
        eligible = false
        token = UUID()
        checkingExit = false
        forceDirectory = nil
    }

    func actionable(_ now: TimeInterval) -> Bool {
        eligible && continuous && !checkingExit && fresh(now)
    }

    func fresh(_ now: TimeInterval) -> Bool { current && (0...15).contains(now - uptime) }
}

// Access is serialized by RunMonitor. A record belongs to one app session only.
final class Record {
    let id = UUID().uuidString
    let root: RunIdentity
    let projectID: String
    let started: Date
    let helperImage: String
    var bindingProof: UUID?
    let baseline: DiskReading?
    var memory: Budget
    var disk: Budget
    var state = RunState.pending
    var ended: Date?
    var endedUptime: TimeInterval?
    var absent = 0
    var members = [RunIdentity: Member]()
    var observed = 0
    var currentBytes: Int64?
    var peak: Int64?
    var delta: Int64?
    var peakGrowth: Int64?
    var invalidBaseline = false
    var survivorBytes: Int64?
    var survivorAlert = false
    var acknowledged = false
    var partial = true
    var outbound: Int64?
    var overlaps = [RunOverlap]()

    init(peer: VerifiedProcess, projectID: String, memory: Int64?, disk: Int64?, at: Date, baseline: DiskReading?) {
        root = peer.identity
        helperImage = peer.image
        self.projectID = projectID
        started = at
        self.baseline = baseline
        self.memory = Budget(limit: memory)
        self.disk = Budget(limit: disk)
        if baseline?.bytes != nil { delta = 0; peakGrowth = 0 }
    }

    var active: Bool { ended == nil || !members.isEmpty }

    func measureDisk(_ reading: DiskReading, now: TimeInterval) {
        guard ended == nil else { return }
        if baseline?.epoch != reading.epoch { invalidBaseline = true }
        if !invalidBaseline, let start = baseline?.bytes, let end = reading.bytes {
            delta = end - start
            peakGrowth = max(peakGrowth ?? 0, end - start)
        } else {
            delta = nil
        }
        disk.observe(delta, memory: false, now: now)
    }

    func measureMemory(complete: Bool, now: TimeInterval) {
        var total: Int64? = 0
        for worker in members.values {
            guard !worker.ambiguous, worker.current, let bytes = worker.sample.footprintBytes,
                  let sum = total, sum <= Int64.max - bytes else {
                total = nil
                break
            }
            total = sum + bytes
        }
        partial = !complete || total == nil || state == .pending || state == .unsampled
        if !complete { total = nil }
        if state == .running {
            currentBytes = total
            if let total { peak = max(peak ?? 0, total) }
            memory.observe(total, memory: true, now: now)
        } else if state == .ended {
            survivorBytes = total
            if members.isEmpty {
                survivorAlert = false
            } else if !acknowledged, let exit = endedUptime, now - exit >= 120,
                      members.values.contains(where: { $0.current }) {
                survivorAlert = true
            }
        }
    }

    var issues: [RunIssue] {
        var result: [RunIssue] = []
        if state == .running {
            if memory.open { result.append(.memoryBudget) }
            if disk.open { result.append(.diskBudget) }
        }
        if survivorAlert { result.append(.workersStillRunning) }
        return result
    }

    func summary(at: Date, now: TimeInterval) -> RunSummary {
        let workers = members.values.map { member in
            let item = member.sample
            return RunWorker(identity: item.identity, name: item.name, parentPID: member.lastParent,
                footprintBytes: member.fresh(now) ? item.footprintBytes : nil,
                isRoot: item.identity == root, ambiguous: member.ambiguous,
                canStop: member.actionable(now),
                canForceQuit: member.actionable(now) && member.forceDirectory != nil,
                lastSeen: member.lastSeen)
        }.sorted { $0.identity.pid < $1.identity.pid }
        let stale = members.values.contains { !$0.fresh(now) }
        return RunSummary(id: id, projectID: projectID, root: root, state: state, startedAt: started,
            endedAt: ended, duration: max(0, (ended ?? at).timeIntervalSince(started)), workers: workers,
            observedWorkerCount: observed, peakMemoryBytes: peak, memoryBytes: stale ? nil : currentBytes,
            startingDiskBytes: baseline?.bytes, startingSampleAge: baseline.map { max(0, started.timeIntervalSince($0.at)) },
            diskDeltaBytes: delta, peakDiskGrowthBytes: peakGrowth, memoryLimitBytes: memory.limit,
            diskLimitBytes: disk.limit, outboundBytes: outbound, overlaps: overlaps, issues: issues,
            survivorBytes: stale ? nil : survivorBytes, partial: partial || stale, acknowledged: acknowledged)
    }
}
