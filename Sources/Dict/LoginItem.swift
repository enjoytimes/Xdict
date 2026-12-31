#if os(macOS)
import Combine
import ServiceManagement

/// The system's registration state, not a separately persisted preference.
enum LoginItemState: Equatable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound
    case unknown

    init(status: SMAppService.Status) {
        switch status {
        case .notRegistered: self = .notRegistered
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        case .notFound: self = .notFound
        @unknown default: self = .unknown
        }
    }
}

/// Inject all system interactions so tests never change the user's login items.
@MainActor
struct LoginItemOperations {
    var status: () -> SMAppService.Status
    var register: () throws -> Void
    var unregister: () throws -> Void
    var openSystemSettings: () -> Void

    static var live: LoginItemOperations {
        LoginItemOperations(
            status: { SMAppService.mainApp.status },
            register: { try SMAppService.mainApp.register() },
            unregister: { try SMAppService.mainApp.unregister() },
            openSystemSettings: { SMAppService.openSystemSettingsLoginItems() }
        )
    }
}

@MainActor
final class LoginItemController: ObservableObject {
    @Published private(set) var state: LoginItemState
    @Published private(set) var errorMessage: String?

    /// Pending approval is deliberately not reported as enabled.
    var isEnabled: Bool { state == .enabled }

    private let operations: LoginItemOperations

    convenience init() {
        self.init(operations: .live)
    }

    init(operations: LoginItemOperations) {
        self.operations = operations
        state = LoginItemState(status: operations.status())
    }

    /// Call when the UI appears or the app becomes active after visiting System Settings.
    /// Keep a failed operation's message visible until the next explicit attempt.
    func refresh() {
        state = LoginItemState(status: operations.status())
    }

    func setEnabled(_ enabled: Bool) {
        errorMessage = nil
        // System Settings may have changed registration since the UI last rendered.
        refresh()
        if enabled {
            // Registering again cannot approve an already pending request.
            guard state != .enabled, state != .requiresApproval else { return }
        } else {
            guard state != .notRegistered else { return }
        }
        do {
            if enabled {
                try operations.register()
            } else {
                try operations.unregister()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        // Even a throwing operation may have changed registration. Never optimistically
        // claim success, or hide a requiresApproval / notFound result as a Boolean.
        refresh()
    }

    func openSystemSettings() {
        operations.openSystemSettings()
    }
}
#endif
