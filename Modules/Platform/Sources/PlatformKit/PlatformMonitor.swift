import AppKit
import Combine

@MainActor
public final class PlatformMonitor: ObservableObject {
    public let demo: Bool
    @Published public private(set) var snapshot = PlatformSnapshot.empty
    @Published public private(set) var loginStatus = LoginStatus.checking
    @Published public private(set) var changingLogin = false
    @Published public private(set) var dockVisible = false
    @Published public private(set) var loginError: String?
    @Published public private(set) var dockError: String?

    private static let dockKey = "Highwater.showDockIcon"
    private let defaults: UserDefaults
    private let login: LoginService
    private let dock: @MainActor (Bool) -> Bool
    private let sample: @Sendable () -> SystemReading
    private let serviceQueue = DispatchQueue(label: "Highwater.login", qos: .userInitiated)
    private let sampleQueue = DispatchQueue(label: "Highwater.platform", qos: .utility)
    private var previous: SystemReading?
    private var sampleGeneration = 0
    private var sampling = false
    private var incidentStart: TimeInterval?
    private var observers: Set<AnyCancellable> = []
    private var loginGeneration = 0
    private var asleep = false

    public convenience init(demo: Bool = false) {
        self.init(demo: demo, defaults: .standard, login: .live, dock: { visible in
            let policy: NSApplication.ActivationPolicy = visible ? .regular : .accessory
            let app = NSApplication.shared
            return app.activationPolicy() == policy || app.setActivationPolicy(policy)
        }, sample: SystemReading.read)
    }

    init(demo: Bool, defaults: UserDefaults, login: LoginService,
         dock: @escaping @MainActor (Bool) -> Bool, sample: @escaping @Sendable () -> SystemReading) {
        self.demo = demo
        self.defaults = defaults
        self.login = login
        self.dock = dock
        self.sample = sample
        if demo { loginStatus = .unavailable }
    }

    public func start() {
        guard !demo, observers.isEmpty else { return }
        applyDock(defaults.bool(forKey: Self.dockKey))
        refreshLoginStatus()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.asleep = true
                self?.stopPolling()
            }.store(in: &observers)
        workspace.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.asleep = false
                self?.sampleIfDue()
            }.store(in: &observers)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshLoginStatus() }.store(in: &observers)
        sampleIfDue()
    }

    public func stop() {
        loginGeneration += 1
        observers.removeAll()
        asleep = false
        stopPolling()
    }

    private func stopPolling() {
        sampleGeneration &+= 1
        sampling = false
        previous = nil
        incidentStart = nil
        snapshot = .empty
    }

    /// Driven by the app scheduler. Only one request may be outstanding.
    public func sampleIfDue(quiet: Bool = false, incident: Bool = false) {
        guard !demo, !asleep, !observers.isEmpty, !sampling else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !incident { incidentStart = nil }
        if incident && incidentStart == nil { incidentStart = now }
        let detailed = incidentStart.map { now - $0 < 60 } ?? false
        let interval: Double = snapshot.reduceBackgroundWork ? 30 : detailed ? 5 : quiet ? 20 : 10
        if let previous, now - previous.uptime < interval - 1 { return }
        sampling = true
        let generation = sampleGeneration
        sampleQueue.async { [weak self, sample] in
            let value = sample()
            Task { @MainActor in
                guard let self, self.sampleGeneration == generation else { return }
                self.sampling = false
                self.snapshot = value.snapshot(after: self.previous)
                self.previous = value
            }
        }
    }

    public func refreshLoginStatus() {
        guard !demo, !changingLogin else { return }
        loginGeneration += 1
        let generation = loginGeneration
        serviceQueue.async { [weak self, login] in
            let status = login.reconcile(nil)
            Task { @MainActor in
                guard let self, generation == self.loginGeneration else { return }
                if self.loginStatus != status { self.loginError = nil }
                self.loginStatus = status
            }
        }
    }

    @discardableResult
    public func setLaunchAtLogin(_ enabled: Bool) async -> Bool {
        guard !demo, !changingLogin else { return false }
        changingLogin = true
        loginGeneration += 1
        defer { changingLogin = false }
        let status = await withCheckedContinuation { continuation in
            serviceQueue.async { [login] in continuation.resume(returning: login.reconcile(enabled)) }
        }
        loginStatus = status
        let success = enabled ? status.registered : status == .disabled
        loginError = success ? nil : "Could not change launch at login. Check Login Items in System Settings."
        return success
    }

    public func setDockVisible(_ visible: Bool) {
        guard !demo, applyDock(visible) else { return }
        defaults.set(visible, forKey: Self.dockKey)
    }

    @discardableResult
    private func applyDock(_ visible: Bool) -> Bool {
        guard dock(visible) else {
            dockError = "Could not change the Dock icon. Try again after you restart Highwater."
            return false
        }
        dockVisible = visible
        dockError = nil
        return true
    }

    /// Call only after user confirmation. A failure leaves a visible error and can be retried.
    @discardableResult
    public func reset() async -> Bool {
        guard !demo, !changingLogin else { return false }
        stop()
        let removed = await setLaunchAtLogin(false)
        defaults.removeObject(forKey: Self.dockKey)
        return applyDock(false) && removed
    }
}
