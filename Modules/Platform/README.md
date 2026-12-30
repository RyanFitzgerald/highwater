# PlatformKit

Link the local Swift package in `Modules/Platform`. Use one main actor object for the app session.

```swift
import PlatformKit

let platform = PlatformMonitor() // @MainActor, ObservableObject
platform.start()                 // after AppKit launches, in live mode only
// In the settings Form
PlatformSettingsView(monitor: platform)
// In the diagnostics Form
PlatformDiagnosticsView(monitor: platform)
// In the scheduler
let reduce = platform.snapshot.reduceBackgroundWork
// Before a confirmed reset
let success = await platform.reset() // unregister login launch and hide the Dock icon
// On quit
platform.stop()
```

Use `PlatformMonitor(demo: true)` for a demo. It does not change system settings.
Set LSUIElement to true in the app. The live monitor applies the saved Dock policy on start.
The app privacy manifest must cover app-only UserDefaults and elapsed time measurements.
The snapshot includes `footprintBytes: UInt64?`, `cpuPercent: Double?`, `onBattery: Bool?`,
`lowPowerMode: Bool` and `thermalState: ProcessInfo.ThermalState`.
A missing value means the measurement is unavailable. Use `$snapshot` for updates.
Show disk, storage, process and notification counters beside PlatformDiagnosticsView.

The monitor samples on a utility queue every 10 seconds. On battery, on UPS power,
in Low Power Mode or above the nominal thermal state, it samples every 30 seconds.
Use `reduceBackgroundWork` to defer optional maintenance. Continue safety checks.
The monitor pauses at sleep and takes a new CPU baseline on wake.
Call `start()` again after a successful reset if the app stays open.
If reset returns false, check `loginError` and `dockError` before reporting success.

The diagnostics view can list the immediate entries of a selected local
`LaunchAgents`, `LaunchDaemons` or `LoginItems` folder. It checks at most 512
entries, skips links and reads no file contents. The names stay in the view
until the user clears the list or leaves the view. Use System Settings to check
approval. Highwater only manages its own login entry.
