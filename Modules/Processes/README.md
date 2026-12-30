# ProcessKit

Use one monitor per app session. Call it from the app timer. The monitor serializes native calls on a utility queue.

```swift
import Foundation
import ProcessKit

let monitor = ProcessMonitor() // Or ProcessMonitor(sessionID: appSessionUUID)
let project = ProcessProject(id: "web", path: "/Users/me/src/web", memoryBudgetBytes: nil)
let tick = await monitor.sample(projects: [project])
for worker in tick.processes where worker.projectID == project.id {
    print(worker.name, worker.id.pid, worker.footprintBytes as Any, worker.evidence.rawValue)
}
if let worker = tick.processes.first {
    await monitor.correct(worker.id, projectID: project.id) // nil removes the correction
}
await monitor.resetContinuity() // On sleep, clock change or collector gap
```

Use the canonical selected absolute path and a stable string ID. Pass projects only. Omit shared caches.
The app can pass validated CLI roots as `registrations: [ProcessRegistration(id: instanceID, projectID: "web", runID: "run1")]` to `sample`.
Use `await monitor.inspect(pid: pid, projects: [project])` for a fresh single PID check. This returns `ProcessIdentity?` and permits a pending CLI peer. It does not change history.
Use `refresh: Set<Int32>` for a targeted directory refresh in `sample`. Set `cpuAlerts: true` to enable the CPU rule.

## Snapshot fields

- `ProcessSnapshot` has `observedAt: Date`, `uptime: TimeInterval`, `coverage: ProcessCoverage`, `censusComplete: Bool`, `processes: [ProcessSample]`, `projects: [ProjectSample]`, `confirmedExits: [ProcessInstanceID]`, `swapUsedBytes: Int64?`, `swapTotalBytes: Int64?` and `duplicateServers: [DuplicateServer]`.
- `ProcessInstanceID` is Hashable and Codable. It has `sessionID: UUID`, `pid: Int32`, `startSeconds: UInt64`, `startMicroseconds: UInt64`. Supply all four fields to its initializer.
- Both `ProcessIdentity` and `ProcessSample` have `id: ProcessInstanceID`, `parentPID: Int32`, `name: String`, `executableID: String?`, `realUID: UInt32`, `effectiveUID: UInt32`, `isSharedLauncher: Bool` and `directoryProjectID: String?`.
- `ProcessSample` also has `projectID: String?`, `runID: String?`, `evidence: OwnershipEvidence` (manual, registered, descendant, directory, likely, ambiguous, shared, unassigned), `footprintBytes: Int64?`, `cpuPercent: Double?`, `cpuFiveMinutePercent: Double?`, `fastGrowth: Bool`, `possibleLeak: Bool`, `minuteLows: [Int64]`, `halfMinuteMedians: [Int64]`, `listeningPorts: [UInt16]`, `deletedOpenBytes: Int64?` and `coverage: ProcessCoverage`.
- `ProjectSample` has `projectID: String`, `footprintBytes: Int64?`, `likelyBytes: Int64`, `budgetEligibleBytes: Int64?`, `budgetExceeded: Bool`, `cpuPercent: Double?`, `cpuFiveMinutePercent: Double?`, `highCPU: Bool`, `newWorkerCount: Int`, `survivingWorkerCount: Int`, `busiestParentPID: Int32?`, `workerBurst: Bool`, `continuingGrowthBytes: Int64?`, `newWorkerBytes: Int64?`, `deletedOpenBytes: Int64?` and `coverage: ProcessCoverage`.
- `DuplicateServer` has `projectID: String`, `name: String`, `instances: [ProcessInstanceID]`, `ports: [UInt16]`. These are possible duplicates.
- `ProcessCoverage` and `OwnershipEvidence` have String raw values. Coverage cases are warming, live, partial, stale, paused, unavailable. A missing measurement is nil. Use confirmed exits for the run tracker. A missing row alone cannot confirm an exit.

The app owns pressure events, refresh intervals, alerts, marks, retention and the decision to permit a process action. A manual correction is never evidence for a process action.

## Run tracker

Map the run root to the current app session. Pass the directory match, the correction flag and confirmed exits to RunKit.

```swift
import RunKit

let roots = runs.registrations.map { root in
    ProcessRegistration(
        id: ProcessInstanceID(sessionID: monitor.sessionID, pid: root.identity.pid,
                              startSeconds: root.identity.startSeconds,
                              startMicroseconds: root.identity.startMicroseconds),
        projectID: root.projectID, runID: root.runID
    )
}
let snapshot = await monitor.sample(projects: [project], registrations: roots)
func runIdentity(_ id: ProcessInstanceID) -> RunIdentity {
    RunIdentity(pid: id.pid, startSeconds: id.startSeconds, startMicroseconds: id.startMicroseconds)
}
let readings = snapshot.processes.map { item in
    RunProcess(identity: runIdentity(item.id), parentPID: item.parentPID, name: item.name,
               projectID: item.directoryProjectID, footprintBytes: item.footprintBytes,
               shared: item.isSharedLauncher, protected: item.executableID == nil,
               manual: item.evidence == .manual)
}
runs.observe(readings, complete: snapshot.censusComplete, at: snapshot.observedAt,
             confirmedExits: snapshot.confirmedExits.map(runIdentity))
```

## Measurement limits

- The executable ID is the image UUID from the Darwin usage record. A missing UUID prevents a continuous trend. A process can change its executable without changing its instance ID.
- `censusComplete` indicates whether both PID lists were complete and all previously tracked or registered PIDs still listed could be identified. A new unreadable process can cause partial coverage. A missing known PID needs two complete observations for exit confirmation.
- The monitor refreshes a directory match on discovery, on parent or image change, on request and within 60 seconds. The monitor keeps only the matching project ID. Select local roots and use one ID per canonical directory.
- The monitor inspects at most 2,048 same-user processes per tick. It prioritizes registered workers and large or growing workers. It rotates the remaining selection. Partial coverage can omit short-lived workers. Monitor calls do not start timers.
- A project budget uses strong evidence only. Set a positive byte limit to enable it. `ProcessProject.suggestedBudgetBytes` is one quarter of physical memory. Use `ProcessLimits` to change growth, CPU and burst thresholds. CPU uses 100% for one core. A five-minute average needs 300 seconds of continuous data.
- The growth flags describe the latest completed buckets. Use one incident per instance. The app handles recovery and notification timing. Use the latest footprint for the current value.
- The monitor reads up to 1,024 file descriptors per assigned worker and returns up to 256 relevant records. It reports TCP listeners only. It makes no connections. Multiple instances of the same image with distinct listening port sets in one project can be intentional. Show them as possible duplicate servers.
- `deletedOpenBytes` counts allocated blocks on regular files with no directory links. Each device and inode pair counts once in a project. Do not add worker totals together. Partial descriptor reads set `resourceCoverage` to partial or unavailable. They do not invalidate the memory reading. This total cannot predict how much space a close operation will release.
- The library does not read arguments, environment variables or file contents. It does not store paths from process working directories, socket addresses or open file names.

## Tests

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test
swift test -c release
```

The native tests use disposable same-user children. One test gives each of two children a local listening socket and the same unlinked file. No client connects. The Node test runs when Node is installed at the default Homebrew location. The fixture includes all §12 vectors. This package evaluates the nine memory vectors.
