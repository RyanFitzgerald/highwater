import Foundation

/// One local review for a process outside a tracked run. No PID lookup by name,
/// session grant, or agent request can create a review through the app.
public actor ManualProcessStop {
    private let system: RunSystem
    private let peer: VerifiedProcess
    private var next: StopAction? = .stop
    private var expires: TimeInterval

    public init?(_ identity: RunIdentity, parentPID: Int32, executableID: String) {
        self.init(identity, parentPID: parentPID, executableID: executableID, system: .live)
    }

    init?(_ identity: RunIdentity, parentPID: Int32, executableID: String, system: RunSystem) {
        guard identity.pid > 1, identity.pid != getpid(), UUID(uuidString: executableID) != nil,
              case .verified(let peer) = system.inspect(identity.pid, false),
              !peer.restricted, peer.identity == identity, peer.parentPID == parentPID,
              peer.image.hasPrefix(executableID.lowercased() + ".") else { return nil }
        self.system = system
        self.peer = peer
        expires = system.uptime() + 60
    }

    /// Each action needs its own explicit confirmation in the app.
    public func submit(_ action: StopAction) async -> StopResult {
        guard next == action else { return .refused }
        next = nil
        let pid = peer.identity.pid
        guard !Task.isCancelled, system.uptime() <= expires,
              case .verified(let current) = system.inspect(pid, false), current == peer,
              action == .stop ? system.terminate(pid) : system.forceQuit(pid)
        else { return .refused }
        await system.delay()
        switch system.inspect(pid, false) {
        case .exited: return .exited
        case .unknown: return .unknown
        case .verified(let current):
            guard current.identity == peer.identity else { return .exited }
            guard current == peer else { return .unknown }
            if action == .stop {
                next = .forceQuit
                expires = system.uptime() + 60
            }
            return .stillRunning
        }
    }
}
