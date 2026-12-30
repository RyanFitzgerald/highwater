# InvestigationKit

Import InvestigationKit. Place InvestigationView in a vertical ScrollView. The view contains two charts and the folder and worker lists. It has no title bar. A tap selects a time bucket. The selection callback is optional.

```swift
let folder = InvestigationFolder(relativePath: ".next/logs", deltaBytes: 500, sizeBytes: nil)
let worker = InvestigationWorker(id: "instance", name: "node", pid: 42, memoryBytes: 500,
    cpuPercent: 3, evidence: .directory, exited: false)
let point = InvestigationSample(time: now, diskBytes: 400, memoryBytes: 500,
    folders: [folder], workers: [worker], diskGap: false, memoryGap: false)
let data = InvestigationData(start: start, end: now, samples: [point],
    folders: [folder], workers: [worker], diskMetric: .allocation, diskLimit: nil,
    memoryLimit: nil, concurrentRuns: nil, simulated: false)

InvestigationView(data: data, onSelect: { (sample: InvestigationSample?) in })
ReportPreview(data: data) // Present in .sheet. Preview uses aliases at first.
let text = InvestigationReport.build(data: data, includeRelativePaths: false)
DeveloperStorageView(roots: [StorageRoot(id: "p", path: path, bytes: totalBytes, shared: false)])
```

Use Date for times, Int64? for byte readings and limits, Int32? for PID and Double? for CPU. The only required arguments for InvestigationData are start, end and samples. Pass .available for independent volume space or .change for signed change instead of .allocation. Sample details apply to that bucket only. Supply full interval details separately on InvestigationData. A nil reading indicates missing data. Set diskGap or memoryGap at the first reading after a break. Supply bounded, ordered samples. Worker evidence is .manual, .registered, .descendant, .directory, .likely, .unknown or .ambiguous.

DeveloperStorageView is a separate, self-contained view for live selected local roots only. Supply exclusions with exclusions: [String] on StorageRoot. It needs a vertical ScrollView. The user starts the read-only metadata check. Docker storage is opt-in. No daemon is contacted. Do not pass live roots during a demo.

## Integration notes

- Pass the project or volume interval as a snapshot. Use stable worker instance IDs and one entry per folder. Use `partial: true` for known incomplete coverage. Use `runNumber:` and `rootExit:` for a run. Supply `initialBytes:`, `ageSeconds:` and `transferBytes:` on a worker when known. The transfer estimate appears in the disclosure.
- `InvestigationView(data:onSelect:onReveal:onCorrect:)` takes optional action handlers. The last two receive an InvestigationFolder and an InvestigationWorker. Validate the current root or instance before acting. Omit these handlers for demo and history. Give the view a new SwiftUI identity when you change projects.
- The report uses worker and folder aliases. The relative path option permits only a fixed set of common developer folder names. Other names stay local. The preview freezes its input. Only **Copy report** writes plain text to the system clipboard.
- For custom storage views, call `try await StorageInventory.inspect(roots:includeDocker:)`. Use canonical local paths. The app must include all exclusions, including its own storage. The check stops at 250,000 entries by default. It checks up to 48 directory levels and keeps up to 1,024 candidates. Missing access, skipped placeholders and limits set `partial`. No data is saved. Keep the main disk monitor as the source for live totals.
- A Git file can represent a linked worktree or a submodule. A complete check with no modification for 30 days flags a possible stale checkout. An unlocked worktree record without a gitdir file also gets a warning. The check never reads the pointer or follows the target. Repeated dependency names do not prove identical contents. Model and Docker matches use known paths and file names. Docker images can be sparse. A size is an allocation estimate, and groups can overlap.

Run `swift test` from this directory with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`. To save offscreen AppKit renders of the inspector and report, set `INVESTIGATION_RENDER_DIR` to an existing output directory.
