# TransferKit

Use one monitor for the app session. It starts disabled. Enable it only after the user opts in.
Use the same process session ID until the app quits.

```swift
import TransferKit

let transfers = TransferMonitor()
await transfers.setEnabled(true)

// At each ProcessKit tick, supply the complete list of assigned, eligible workers.
// Exclude shared, uncertain and unassigned workers.
let owners = tick.processes.compactMap { worker -> TransferOwner? in
    guard let project = worker.projectID,
          worker.evidence.budgetEligible, !worker.isSharedLauncher,
          let executable = worker.executableID else { return nil }
    return TransferOwner(
        pid: worker.id.pid, startSeconds: worker.id.startSeconds,
        startMicroseconds: worker.id.startMicroseconds,
        realUID: worker.realUID, effectiveUID: worker.effectiveUID,
        executableID: executable, projectID: project, runID: worker.runID)
}
// App groups are optional. Use only the host groups from the same census.
// Build each TransferAppMember from a TransferProcess and the host app ID.
// Supply an empty list if app membership is unknown.
let members: [TransferAppMember] = []
await transfers.update(owners, members: members, uptime: tick.uptime, complete: tick.censusComplete)
let snapshot = await transfers.snapshot()
let macBytes = snapshot.interval?.mac
let appBytes = snapshot.interval?.apps["com.example.editor"]
let sent = snapshot.projects["web"]?.fiveMinutes?.sentBytes
let received = snapshot.runs["run1"]?.total?.receivedBytes
for alert in snapshot.alerts {
    // Key the incident by alert.projectID. Use alert.runIDs as evidence.
    print(alert.sentBytes)
}

await transfers.endRun("run1") // Only on confirmed exit. Save the last total first.
await transfers.sleep()
await transfers.wake() // Supply a fresh process tick after wake.
await transfers.retry() // When requested by the user
await transfers.setEnabled(false)
await transfers.shutdown() // Await this before the app quits.
```

All monitor calls are asynchronous. Poll the snapshot on the app timer.
`TransferSnapshot` has `coverage: TransferCoverage`, `reason: String?`, `observedAt: Date?`,
`projects` and `runs` keyed by String, and `alerts: [TransferAlert]`.
Coverage values are `disabled`, `warming`, `live`, `partial`, `stale`, `paused` and `unavailable` (String raw values).
Each `TransferEstimate` has `coverage`, `fiveMinutes: TransferBytes?` and `total: TransferBytes?`.
Counts are Int64. Missing counts mean unknown. Totals include observed intervals only.
An active alert has a Boolean `recovering` value and the fields `projectID: String`, `runIDs: [String]`, `sentBytes: Int64` and `thresholdBytes: Int64`.
The app owns incident history, notification limits, snooze and settings.
A missing measurement cannot confirm recovery.

## Mac and app readings

The latest `interval` contains one measured sample. Divide each byte count by `seconds` for the average rate. The interval ends at `observedAt`. The next header confirms it about 15 seconds later. Expect the first Mac reading in about 30 seconds, plus the time to the next app refresh.

The Mac estimate sums all valid rows from the same helper. It works without projects or app assignments. It can include system processes and other users. A nonzero `rejectedRows` means partial coverage. Empty or stale blocks do not supply a zero. The monitor discards the interval on sleep, failure or disable.

The `apps` dictionary contains only groups with measured processes. A process must have the same identity and host group at both ends of the interval and in each intervening census. Missing or invalid members make the group partial. Check `partialApps` before displaying each app. App and project readings can overlap. Never add them to the Mac estimate or to each other. Mac and app readings cannot trigger upload warnings.

## Collection and coverage

- Use `ProcessInfo.processInfo.systemUptime` for census times. Supply the process executable UUID as a string. The collector checks the real and effective user, PID, start time and executable UUID again at each boundary. A missing, conflicting or changed assignment breaks coverage.
- Call `await transfers.resetContinuity()` after a clock change. Call `await transfers.removeProject(id)` to discard that project's estimates when the user removes it. Disable the monitor to discard all estimates.
- Set an optional positive limit with `await transfers.setThreshold(sentBytes: limit)`. The default is 500 MiB. A full, continuous five-minute window is required. The rule uses whole intervals with 250 ms of timer tolerance. Two valid evaluations below 80% clear the alert. A missing evaluation cannot clear it. Use the scope coverage before you resolve an incident.
- `totalIsPartial` identifies a gap in the cumulative total. An interval without an explicit row has no measured zero. A run or project with matched workers can still show observed bytes when another worker is missing. A run with full coverage can alert even if project coverage is partial.
- The helper reads per-process numeric deltas on non-loopback interfaces. LAN traffic can count. A proxy, VPN, VM or short-lived worker can hide activity. The estimate does not identify a destination or prove that data left the local network.
- The next header closes each block. The monitor drops the first complete, nonempty block. Estimates normally arrive one interval late. It rejects a missing or repeated boundary outside the 12 to 18 second cadence. It retains at most 8 KiB per line, 64 fields, 16,384 rows and 2 MiB of input per block. It keeps numeric rows, the boundary marker and one incomplete line. It discards unfinished data on shutdown.
- The monitor rejects both counters for a PID if either value is invalid. The affected scope then has incomplete coverage. If a block has no valid rows because all counters failed validation, the helper stops. Duplicate PIDs, invalid headers and ambiguous boundaries also stop the helper.
- The monitor stops after 60 seconds without a complete sample. It retries a timeout or unexpected exit after 5, 15 and 45 seconds. Other failures require a manual retry. The helper stops if its footprint exceeds 100 MiB or its mean CPU exceeds 1% after the first minute. Use `helperPID` and `retries` in diagnostics. The app must also check the combined idle budget.

## Tests

Run these commands from this directory. The live test starts the local helper. It generates no traffic.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test
TRANSFERKIT_LIVE=1 swift test -c release --filter HelperTests
```

## Local verification

On macOS 26.6.2 with Xcode 27.3, the installed helper sent an unnamed process column, integer `bytes_in` and `bytes_out` columns and a trailing comma. Each 15-second block began with a header. There was no time column. A regular output pipe yielded no bytes in 61 seconds. A raw pseudo-terminal delivered each header promptly. An empty open input pipe prevented an expensive loop when the helper read end of file.

The final 65-second Release check on an Apple M4 Pro with 48 GiB and power mode 0 sampled physical footprint 13 times, five seconds apart. The helper used 0.523% of one core and peaked at 4,587,784 bytes. The helper and test runner together used 0.528% and peaked at 12,239,760 bytes. The nearest-rank p95 for 13 samples is the maximum. This check used no app UI, projects or generated network traffic. It verified shutdown on sleep, disable and quit. The second test confirmed that an unexpected exit stopped collection and that manual retry started a new helper.

An earlier test stopped on an invalid numeric field. No raw output was retained. The final parser isolates rejected counter pairs by PID. Synthetic tests cover negative, malformed and oversized counters.

The ten-minute full app benchmark, macOS 14 and an independent live transfer remain unverified. The byte-count test uses synthetic deltas.
