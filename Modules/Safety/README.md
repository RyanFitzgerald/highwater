# SafetyKit

Use one rule value for each volume, project, or folder. Use one alert engine for the app.
All times in rules are monotonic seconds. Supply a new integer epoch after a gap or a change of scope.
Pass nil for missing measurements. Discard rules for removed scopes.

```swift
import Foundation
import SafetyKit

var volume = VolumeRule() // or VolumeRule(reserveBytes: ...)
var disk = GrowthRule() // or GrowthRule(fiveMinuteBytes: ..., hourBytes: ...)
var pressure = PressureRule()
var alerts = AlertEngine()
let now = Date()
let t = ProcessInfo.processInfo.systemUptime
let v = volume.observe(availableBytes: 30_000_000_000, at: t, epoch: 1)
// v.etaMinutes: Int?, v.minutesToReserve: Double?, v.fastLossBytes: Int64?
// v.nextSampleSeconds: TimeInterval, v.reserveBytes: Int64, v.signal.severity: Severity
let g = disk.observe(totalBytes: 1000, at: t, epoch: 1)
// g.fiveMinuteDelta and g.hourDelta: Int64? (signed). Call again each minute if clean.
// For an identified move, pass relocationBytes: signedChange to remove it from growth.
let p = pressure.observe(.warning, at: t, epoch: 1) // .normal, .warning, .critical or nil
// Repeat the latest known signal on a timer for warning and recovery.
// p.refreshProcesses: Bool
let decision = alerts.evaluate(v.signal, family: "volume", scopeID: "volume-id", at: now, uptime: t)
// Also evaluate g.signal and p.signal with families "growth" and "pressure".
// decision.incident: Incident?, decision.shouldNotify: Bool, decision.changed: Bool
// alerts.active: [Incident]. Severity = .none, .warning, .critical
if let incident = decision.incident {
    // incident.id, .family, .scopeID, .state, .severity, .firstSeen, .lastSeen,
    // .peak, .measured, .threshold, .stale, .snoozedUntil
    _ = alerts.snooze(id: incident.id, until: now.addingTimeInterval(900))
}
```

Use a single HistoryStore on a background queue. Calls are synchronous and throw on storage failure.
Use a dedicated private directory. Store opaque IDs only. Supply the owning project ID for folder data.

```swift
let store = try HistoryStore(url: databaseURL)
try store.record([Metric(scopeID: "project-id", kind: "disk", at: now, value: 1000, epoch: 1)])
let points = try store.series(scopeID: "project-id", kind: "disk", from: start, to: now, limit: 300)
// MetricBucket has start, minimum, maximum, last, count, coverage and resolutionSeconds.
if decision.changed, let incident = decision.incident { try store.save(incident) }
let recent = try store.incidents(since: start)
alerts = AlertEngine(restoring: recent)
try store.save(Mark(at: now, projects: ["project-id": 1000], volumes: ["volume-id": 30_000_000_000]))
let mark = try store.mark(at: now) // Mark? with at, projects, volumes
try store.maintain(at: now)
let stats = try store.diagnostics() // totalBytes, reusableBytes, detailLimited, overBudget
try store.purge(projectID: "project-id")
try store.clearHistory()
```

## Integration

Use one stable family and scope ID for all variants of a rule. Supply the project ID for each related incident.
Call `Signal.combined([folder.signal, root.signal])` to merge related growth signals. Put the most specific folder first.
An unavailable or dirty source must supply `.missing` or non-live coverage. Do not carry its previous total forward.
On restart, pass `alertOpen: true` to the volume rule for an active incident. The first valid reading can trigger a capacity warning.
For an estimate below one minute, use `minutesToReserve` to select “Under 1 min”.

Call `evaluate` for each new measurement and for quiet ticks. Use `notificationsEnabled: false` for in-app alerts only.
Save each changed incident and the return value of each snooze or acknowledgement. Call `prune(at:)` once per minute.
A missing signal interrupts recovery. Restoration marks active incidents stale until a valid sample arrives.
A cooldown starts on resolution. Escalation can break an ordinary snooze once.
Group related ordinary notifications in the caller. Deliver critical notifications immediately.
Use `incident(id:)` to open a saved incident from a notification.

## Storage limits

- Record at most 256 measurements in each batch. Use signed bytes and kind `folderChange` for sparse changes.
  For this kind, `last` is the sum of changes in the bucket. Use opaque folder IDs and supply `projectID`.
- Query up to seven days at once. Bucket start times include both endpoints. Align the start time to the desired bucket boundary.
  A chart contains at most 2,048 points. Do not draw a continuous line through partial coverage or across different epochs.
- Call `maintain(at:)` on startup and each minute. It expires old rows in small batches.
  Minute data covers approximately one day. The cutoff aligns with a 15-minute boundary.
  Coarse summaries, folder changes, and the current mark expire after seven days. Closed incidents expire after 14 days.
- The default soft limit is 96 MiB. The hard target is 128 MiB. These limits apply to this database and its side files.
  If the app has another database, set smaller limits to leave space for it.
  The store reuses free pages. It removes fine detail first. It preserves the mark and active incidents during cleanup.
  Check `detailLimited`, `writesPaused`, and `overBudget`. A write transaction can temporarily increase the WAL size.
- On a storage error, keep the in-memory rules active. The caller controls the storage warning and retry schedule.
  Do not pass user paths, command lines, or file contents as IDs or reasons.

## Tests

Run the following commands from this directory.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test
```

The tests use the volume cases in the supplied rule fixture, simulated times, and disposable SQLite databases.
They do not sample a live volume or generate system memory pressure.
