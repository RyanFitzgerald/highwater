# DiskKit

Keep one monitor alive. Use a stable ID for each selection and a new ID to relink a replaced root. Supply an app-owned database URL. Its parent directory is excluded from all watches. Use nil for a temporary memory index.

```swift
import DiskKit

let monitor = DiskMonitor(databaseURL: support.appendingPathComponent("disk.sqlite")) { snapshot in
    // Called on a serial background queue. Save each batch before coalescing UI updates.
    Task { @MainActor in model.receive(snapshot) }
}
monitor.setRoots([DiskRoot(id: "project-1", path: path, exclusions: [".scratch"])])
monitor.pause()   // before sleep
monitor.resume()  // on wake or a clock gap
monitor.refreshActiveDirectories() // on unexplained rapid volume loss
monitor.stop()    // release streams and close database, retain index for restart
```

`setRoots(_:)` replaces the complete selection. Removed IDs are purged. Exclusions are literal root-relative paths. Call `monitor.reset()` to stop and clear the disk index. Methods enqueue work and return immediately. Pass a trailing completion closure to stop or reset to wait for database close.

Each callback carries one `DiskSnapshot`. Use `id: String`, `totalBytes: Int64` (exclusive), `inclusiveBytes: Int64`, `health: DiskHealth` (.warming, .live, .partial, .stale, .paused, .unavailable), `reason: String?`, `lastUpdate: Date?`, `epoch: UUID`, `filesVisited: Int`, `directoriesVisited: Int`, `diagnostics: DiskDiagnostics`, `deltaBytes: Int64` and `changes: [DiskChange]`. Only .live is a measurement. The first live sample of each epoch has zero delta. Store each batch once. Changes are direct folder deltas for this batch only, including removals. Each has `relativePath: String` (empty for root), `deltaBytes: Int64`, `time: Date`, `movedOrAdded: Bool`. Totals are allocation estimates. Keep volume sampling and history separate.

## Measurement rules

- Count each regular file entry by its allocated blocks, including hidden files. Skip symlink targets, nested devices, and dataless entries. Hard links, sparse files, and APFS clones make the result an estimate. No file contents are read.
- The deepest selection owns each path. Sum only live exclusive totals. Inclusive totals also contain the last published values of nested selections. Check each nested selection for coverage before using that sum.
- Keep display history outside this package. A batch contains each changed folder at most once. Each path is relative to the selected root. A directory move with a verified identity appears in `relocations`. Only its size change contributes to the folder deltas. A file move between folders gives one negative and one positive direct delta. Its net root change is zero.
- A folder can include `largestFiles`. Names stay in memory. A nil file delta means that no comparable sample exists. Describe a file as growing only if its delta is positive.
- A non-live snapshot can contain an older total. Do not append it to a time series. A new epoch starts after a coverage gap. During recovery, display the health and reason until a new live snapshot arrives.

## Limits and storage

The serial worker rotates between roots after 1,024 entries or about 20 ms. It caps pending paths at 4,096. Overflow starts a new baseline. A batch can contain up to 4,096 changed paths. Check `diagnostics.detailTruncated` before treating a list as complete. All roots share a limit of 180,000 directories. A large root can use capacity that the other roots do not need. When the limit is reached, a root that needs more entries becomes unavailable.

The initial scan uses default priority on the serial worker. Routine event processing uses utility priority. On supported volumes, the worker reads batches of metadata with `getattrlistbulk`. It can use `readdir` and `fstatat` when the volume does not support bulk reads. It does not read file contents.

Use `diagnostics.scannedBytes` only to show progress. It is not a baseline. The indexed counts exclude repeat visits. File counts can be unknown when the worker resumes an older index. Live snapshots include the six largest top-level allocations when the root has at most 4,096 immediate subfolders. An empty path represents files directly in the root.

`diagnostics.queueDepth` counts pending and batched paths across all roots at publication. `diagnostics.peakQueueDepth` retains the highest count since the last stop or reset, including changes between publications.

SQLite stores one row per directory. The database uses WAL and limits the main file to 12,288 pages. Use a separate app-owned folder for the database. A partial generation disables replay until a complete scan succeeds. A complete generation and its event cursor commit together. A storage failure leaves the worker running in memory and sets a reason. Check `diagnostics.memoryOnly` and `reason` to distinguish a failure from an intentional memory index.

Every five seconds, the monitor can check 32 recently active files. After 60 quiet seconds, these checks stop. A check queues the parent directory for measurement. An idle audit on AC power checks up to 32 active folders per hour. Event loss, a changed stream UUID, or a cursor regression starts reconciliation. The worker checks disconnected roots again after 30 seconds and requires the original identity.

## Tests

Run these commands from this folder on macOS.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test
swift test -c release --parallel
```

The tests create and remove unique temporary folders. They use real FSEvents and independent metadata counts. Synthetic event flags test recovery. A small SQLite page limit tests full-storage handling without filling the volume. The checkpoint tests close and reopen the database between commits. They do not force a system crash.

See [DiskKit Release stress checks](../../DISK-RESULTS.md) for the index, wide directory and churn workloads.

## One-time storage reports

Call `StorageReport.scan(_:progress:)` from a cancellable background task after the user selects a scope. Progress updates run on that task up to twice a second. The scan shares the metadata reader with the disk monitor. It creates no event stream or database. The startup scan follows macOS firmlinks under the visible root and excludes the raw Data mount. It skips symbolic links, other devices and dataless placeholders.

The report stores up to 100 files, 50 contributors per category, and 30 items per retained directory. The scan favors allocations of at least 16 MiB below the first level. It prunes smaller breakdowns when the directory map exceeds 4,096 entries. These limits affect detail only. The scanner checks 80 directory levels, records up to eight skipped paths and deduplicates up to 250,000 hard-linked file identities. Check `totals.skipped` and `linkLimitReached` before interpreting the figures.
