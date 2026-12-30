import Foundation
import ServiceManagement
import Testing
@testable import PlatformKit

private func reading(_ t: Double, _ cpu: Double?, wall: Double? = nil,
                     power: PlatformSnapshot.Power = .ac,
                     low: Bool = false, thermal: ProcessInfo.ThermalState = .nominal) -> SystemReading {
    SystemReading(date: Date(timeIntervalSince1970: wall ?? t), uptime: t, cpuSeconds: cpu,
                  footprint: 1_048_576, power: power, lowPowerMode: low, thermalState: thermal)
}

@Test func countersAndGaps() {
    let first = reading(5, 6)
    #expect(first.snapshot(after: nil).cpuPercent == nil)
    #expect(reading(15, 18).snapshot(after: first).cpuPercent == 120)
    #expect(reading(15, 6).snapshot(after: first).cpuPercent == 0)
    for invalid in [reading(5, 7), reading(15, nil), reading(6, 5), reading(100, 8),
                    reading(10, 9, wall: 500), reading(3, 6), reading(15, .infinity)] {
        #expect(invalid.snapshot(after: first).cpuPercent == nil)
    }
}

@Test func powerPolicy() {
    #expect(!reading(0, 0).snapshot(after: nil).reduceBackgroundWork)
    #expect(reading(0, 0, power: .unknown).snapshot(after: nil).onBattery == nil)
    #expect(reading(0, 0, power: .battery).snapshot(after: nil).onBattery == true)
    for sample in [reading(0, 0, power: .battery), reading(0, 0, power: .ups), reading(0, 0, low: true),
                   reading(0, 0, thermal: .fair), reading(0, 0, thermal: .serious), reading(0, 0, thermal: .critical)] {
        #expect(sample.snapshot(after: nil).reduceBackgroundWork)
    }
}

@Test func realSelfMeasurement() throws {
    let reading = SystemReading.read()
    #expect(try #require(reading.footprint) > 0)
    #expect(try #require(reading.cpuSeconds) >= 0)
}

@Test func mapServiceStatus() {
    #expect(LoginStatus(.notRegistered) == .disabled)
    #expect(LoginStatus(.enabled) == .enabled)
    #expect(LoginStatus(.requiresApproval) == .requiresApproval)
    #expect(LoginStatus(.notFound) == .unavailable)
}

private final class FakeService: @unchecked Sendable {
    private let lock = NSLock()
    private var current = LoginStatus.disabled
    private var requests: [Bool] = []
    var changes: [Bool] { lock.withLock { requests } }
    var login: LoginService {
        LoginService(status: { self.lock.withLock { self.current } }, apply: { requested in
            self.lock.withLock {
                self.requests.append(requested)
                self.current = requested ? .requiresApproval : .disabled
            }
        })
    }
}

@Test @MainActor func loginDockAndReset() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let fake = FakeService()
    var policies: [Bool] = []
    let monitor = PlatformMonitor(demo: false, defaults: defaults, login: fake.login,
                                  dock: { policies.append($0); return true }, sample: { reading(0, 0) })
    monitor.start()
    monitor.start()
    #expect(await monitor.setLaunchAtLogin(true))
    #expect(monitor.loginStatus == .requiresApproval)
    #expect(await monitor.setLaunchAtLogin(true))
    monitor.setDockVisible(true)
    monitor.stop()
    monitor.start()
    #expect(monitor.dockVisible)
    #expect(await monitor.reset())
    #expect(monitor.snapshot.sampledAt == nil)
    #expect(monitor.loginStatus == .disabled)
    #expect(!monitor.dockVisible)
    #expect(policies == [false, true, true, false])
    #expect(fake.changes == [true, false])
    #expect(defaults.persistentDomain(forName: suite)?.isEmpty != false)
}

@Test @MainActor func demoMakesNoCalls() async {
    let login = LoginService(status: { Issue.record("Unexpected status request"); return .unavailable },
                             apply: { _ in Issue.record("Unexpected registration change") })
    let monitor = PlatformMonitor(demo: true, defaults: .standard, login: login,
                                  dock: { _ in Issue.record("Unexpected Dock policy"); return true },
                                  sample: { Issue.record("Unexpected sample"); return reading(0, 0) })
    monitor.start()
    monitor.refreshLoginStatus()
    monitor.setDockVisible(true)
    #expect(await !monitor.setLaunchAtLogin(true))
    #expect(await !monitor.reset())
    #expect(!monitor.dockVisible)
    #expect(monitor.loginStatus == .unavailable)
}

@Test @MainActor func failuresAreVisible() async {
    let login = LoginService(status: { .disabled }, apply: { _ in throw CocoaError(.userCancelled) })
    let monitor = PlatformMonitor(demo: false, defaults: .standard, login: login,
                                  dock: { _ in false }, sample: { reading(0, 0) })
    #expect(await !monitor.setLaunchAtLogin(true))
    #expect(monitor.loginError != nil)
    #expect(!monitor.loginStatus.registered)
    monitor.setDockVisible(true)
    #expect(!monitor.dockVisible)
    #expect(monitor.dockError != nil)
}

@Test func inventoryOnlyUsesDirectEntries() async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let folder = root.appendingPathComponent("LaunchAgents")
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }
    let file = folder.appendingPathComponent("one.plist")
    try Data("private content".utf8).write(to: file)
    try manager.createSymbolicLink(at: folder.appendingPathComponent("two.plist"), withDestinationURL: file)
    try manager.createDirectory(at: folder.appendingPathComponent("nested.plist"), withIntermediateDirectories: false)
    let inventory = try await ServiceInventory.load(from: folder)
    #expect(inventory.names == ["one.plist"])
    #expect(!inventory.partial)
    await #expect(throws: ServiceInventory.Failure.self) { try await ServiceInventory.load(from: root) }
    let alias = root.appendingPathComponent("LaunchDaemons")
    try manager.createSymbolicLink(at: alias, withDestinationURL: folder)
    await #expect(throws: ServiceInventory.Failure.self) { try await ServiceInventory.load(from: alias) }
}

@Test @MainActor func monitorPublishesAndStops() async throws {
    let service = FakeService()
    let monitor = PlatformMonitor(demo: false, defaults: .standard, login: service.login,
                                  dock: { _ in true }, sample: { reading(10, 1, power: .battery) })
    monitor.start()
    defer { monitor.stop() }
    for _ in 0..<100 where monitor.snapshot.sampledAt == nil || monitor.loginStatus == .checking {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(monitor.snapshot.onBattery == true)
    #expect(monitor.snapshot.reduceBackgroundWork)
    #expect(monitor.snapshot.cpuPercent == nil)
    #expect(monitor.loginStatus == .disabled)
    #expect(service.changes.isEmpty)
    monitor.stop()
    #expect(monitor.snapshot.sampledAt == nil)
}

@Test @MainActor func resetReportsRefusedUnregistration() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let login = LoginService(status: { .requiresApproval }, apply: { requested in
        #expect(!requested)
        throw CocoaError(.fileWriteNoPermission)
    })
    let monitor = PlatformMonitor(demo: false, defaults: defaults, login: login,
                                  dock: { _ in true }, sample: { reading(0, 0) })
    #expect(await !monitor.reset())
    #expect(monitor.loginError != nil)
    #expect(monitor.loginStatus == .requiresApproval)
}

@Test func hostAndSelfCostMeasurements() throws {
    let first = SystemReading.read()
    let sample = first.snapshot(after: nil)
    #expect(try #require(sample.memoryBytes) > 0)
    #expect(sample.systemCPUPercent == nil)
    #expect(sample.bytesWritten != nil)
    #expect(sample.idleWakeupsPerSecond == nil)
    var later = reading(30, 5)
    var prior = reading(10, 2)
    later.wakeups = 120
    prior.wakeups = 90
    #expect(later.snapshot(after: prior).idleWakeupsPerSecond == 1.5)
    #expect(later.snapshot(after: prior).interval == 20)
    later.wakeups = 1
    #expect(later.snapshot(after: prior).idleWakeupsPerSecond == nil)
    #expect(reading(55, 6, wall: 100).snapshot(after: prior).interval == nil)
}

@Test func assertionStatusIsLimitedToKnownCategories() {
    #expect(SystemReading.activeAssertions([:]) == nil)
    #expect(SystemReading.activeAssertions(["PreventSystemSleep": 1, "Private reason": 1]) == nil)
    #expect(SystemReading.activeAssertions(["PreventUserIdleSystemSleep": 0]) == [])
    let active = SystemReading.activeAssertions([
        "PreventUserIdleSystemSleep": 1, "PreventUserIdleDisplaySleep": 255,
        "NetworkClientActive": 0, "Private reason": 1
    ])
    #expect(active == ["Idle sleep", "Display sleep"])
}

@Test func invalidIdleTimeIsUnavailable() {
    #expect(PlatformSnapshot.validIdleSeconds(0, uptime: 30) == 0)
    #expect(PlatformSnapshot.validIdleSeconds(15, uptime: 30) == 15)
    for value: Double in [-1, 31, .nan, .infinity, .greatestFiniteMagnitude] {
        #expect(PlatformSnapshot.validIdleSeconds(value, uptime: 30) == nil)
    }
}

@Test func graphicsCheckAllowsNoMetalDevices() {
    let snapshot = GraphicsSnapshot.read()
    #expect(snapshot.elapsedSeconds.isFinite && snapshot.elapsedSeconds >= 0)
    for device in snapshot.devices {
        #expect(!device.name.isEmpty)
        if let limit = device.recommendedWorkingSetBytes { #expect(limit > 0) }
    }
}
