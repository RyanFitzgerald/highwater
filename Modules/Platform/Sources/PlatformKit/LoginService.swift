import Foundation
import ServiceManagement

public enum LoginStatus: Sendable, Equatable {
    case checking, disabled, enabled, requiresApproval, unavailable

    public var registered: Bool { self == .enabled || self == .requiresApproval }

    init(_ status: SMAppService.Status) {
        switch status {
        case .enabled: self = .enabled
        case .notRegistered: self = .disabled
        case .requiresApproval: self = .requiresApproval
        case .notFound: self = .unavailable
        @unknown default: self = .unavailable
        }
    }
}

struct LoginService: Sendable {
    let status: @Sendable () -> LoginStatus
    let apply: @Sendable (Bool) throws -> Void

    static let live = LoginService(
        status: { LoginStatus(SMAppService.mainApp.status) },
        apply: { enabled in
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        }
    )

    // Always reconcile with the OS. Approval may change while the settings window is open.
    func reconcile(_ requested: Bool?) -> LoginStatus {
        let current = status()
        guard let requested, current != .unavailable, current != .checking,
              current.registered != requested else { return current }
        // A failed call can still change the approval state.
        try? apply(requested)
        return status()
    }
}
