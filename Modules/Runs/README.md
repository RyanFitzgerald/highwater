# RunKit

Keep one monitor for the app session. Methods are synchronous and thread safe.
Call on a background queue. Use only selected projects. Omit shared caches.
Do not start the service or call stop in demo mode.

```swift
import RunKit

let runs = RunMonitor()
runs.setProjects([RunProject(id: projectID, path: path)])
runs.observeDisk(projectID: projectID, bytes: totalBytes, epoch: epoch.uuidString, at: Date())
// Pass nil bytes for a gap. Change the epoch for a new baseline.
let server = RunServer(monitor: runs)
try server.start()  // retain server and call server.stop() at shutdown
let key = RunIdentity(pid: pid, startSeconds: UInt64(seconds), startMicroseconds: UInt64(micros))
let sample = RunProcess(identity: key, parentPID: ppid, name: name,
                        projectID: cwdProjectID, footprintBytes: footprint,
                        shared: false, protected: false, manual: false)
runs.observe([sample], complete: true, at: Date()) // all same-user samples once per census
let rows: [RunSummary] = runs.summaries
let owners: [RunIdentity: String] = runs.membership // unambiguous live instance to project ID
let active = runs.hasActiveRuns // include survivors and pending roots in fast sampling
for run in rows {
    // id: String, projectID: String, state: .pending/.running/.ended/.unsampled
    // startedAt: Date, endedAt: Date?, root: RunIdentity, workers: [RunWorker]
    // peakMemoryBytes, memoryBytes, diskDeltaBytes, peakDiskGrowthBytes: Int64?
    // memoryLimitBytes, diskLimitBytes: Int64?, observedWorkerCount: Int
    // overlappingRunIDs: [String], survivorBytes: Int64?, survivors: [RunWorker]
    // issues: [RunIssue] (.memoryBudget, .diskBudget, .workersStillRunning)
    for worker in run.workers {
        // identity, name, parentPID, footprintBytes, isRoot, ambiguous, canStop
        if let ticket = runs.prepareStop(worker.identity) {
            // Show the confirmation sheet. Use ticket.name, .identity, .projectID.
            // Only after explicit user confirmation, call
            // let result = await runs.stop(ticket) // .exited/.stillRunning/.unknown/.refused
        }
    }
    // On Keep running, call runs.keepRunning(runID: run.id)
}
runs.gap() // before sleep or on a clock gap
runs.clearHistory() // removes finished runs with no survivors
```

Use `Sources/highwater/main.swift` for the CLI target. Link RunKit.
Use `RunCLI.main()` as the entry point. Run budgets are alerts only.
Highwater does not install a hard OS quota.

Pass `confirmedExits: [RunIdentity]` after `at:` to use verified exit events.
For ProcessKit, pass `directoryProjectID` for the sample project, and
`manual: worker.evidence == .manual`. Supply `runs.registrations` to ProcessKit
on each tick. Each entry has `identity: RunIdentity`, `projectID: String`,
and `runID: String`. Only live registered roots appear here. The service
verifies the new image from the Mac. There is no need to sample the CLI itself.

Pass the canonical path for each project. Supply the same paths to ProcessKit.
Pass `shared: worker.isSharedLauncher` and `executableID: worker.executableID`.
Use `worker.identity.startSeconds` and `startMicroseconds` to calculate age.
Use `run.overlaps` for the start and end dates of shared activity.
For each project, show the change in allocation only once. Keep run values
separate from that total. A change in allocation does not identify the writer.
Call `runs.observeOutbound(runID: id, totalBytes: bytes)` for a valid cumulative
network estimate. Use nil for a coverage gap.

For a user request to install the CLI, call
`try RunCLI.install(from: bundledHelperURL)`. This makes a symbolic link in
`~/.local/bin`. It fails if the name is in use. It leaves shell profiles unchanged.
Call `runs.prepareStop` only for the selected live worker. Offer Activity Monitor if
this returns nil or the result of `stop` is refused or unknown. Show the risk of
lost work. For a session, call `prepareSessionStop` and show the individually verified tickets. Pass only selected tickets to `stopSession`. Each ticket must belong to the same run. Only an individual worker that survived a verified stop can receive a new `.forceQuit` ticket. Ask for separate confirmation before using it. PID signalling has a small race after the final identity check.

## Command line

```sh
highwater run --memory 6GiB --disk-growth 4GiB -- npm run dev
highwater status --json
highwater runs --json --limit 40
```

Each page has at most 20 rows. The CLI can combine up to 200 rows.
Check `truncated` and `nextCursor` for more data. Project IDs are aliases for
this app session. Null indicates missing data. The two disk growth values in a
run row apply to the entire project. The service does not send process names,
paths, arguments or environment data.

RunKit holds live state in memory. It retains up to 1,024 summaries and
accepts up to 256 active runs. It removes inactive summaries older than 14 days
when a new run starts. The app owns history storage. Do not restore live
membership or authorization from history.

## Checks

Run these commands in `Modules/Runs` with the app closed for the live CLI test.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test
python3 Tests/Terminal/ctrl_c.py .build/debug/highwater
```

The signal test uses a dedicated child that runs `/bin/cat` with pipes.
The terminal check starts a separate child with its own pseudo-terminal.


## Local agent service

Run the bundled helper with `highwater mcp`. It accepts newline-delimited JSON-RPC on standard input and writes only protocol responses on standard output. It supports MCP revisions 2024-11-05, 2025-03-26, 2025-06-18 and 2025-11-25. It advertises tools only. Input frames have a 64 KiB limit. The service reserves up to four in-flight app lookups. The CLI waits up to 1.5 s per lookup.

The app supplies an optional `AgentHandler` when it creates the run service. The helper sends typed requests. The server checks the peer and resolves the current project from the helper's working directory. The handler checks access, mode, project and action again. The Unix socket limits access to the Mac account. The executable name is a routing check and does not authenticate a specific MCP client. Only enable access when you trust the local clients on that account.

The agent access setting governs these MCP tools. Existing `status`, `runs` and command registration remain independent. See [setup and examples](../../README.md#connect-an-agent-with-mcp).
