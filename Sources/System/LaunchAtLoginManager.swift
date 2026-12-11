import Foundation
import ServiceManagement

/// Abstraction over `SMAppService.mainApp` so unit tests can verify Launch-at-Login
/// state queries, registration, unregistration, and error handling without mutating macOS Login Items.
@MainActor
public protocol LaunchAtLoginBackend: AnyObject {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

/// Live `SMAppService.mainApp` backend.
@MainActor
public final class LiveLaunchAtLoginBackend: LaunchAtLoginBackend {
    public init() {}

    public var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    public func register() throws {
        try SMAppService.mainApp.register()
    }

    public func unregister() throws {
        try SMAppService.mainApp.unregister()
    }
}

/// Production Launch-at-Login manager backed by `SMAppService.mainApp` (SPEC §13 Tab 1).
@MainActor
public final class LaunchAtLoginManager: LaunchAtLoginManaging {
    private let backend: any LaunchAtLoginBackend

    public init(backend: (any LaunchAtLoginBackend)? = nil) {
        self.backend = backend ?? LiveLaunchAtLoginBackend()
    }

    public var status: SMAppService.Status {
        backend.status
    }

    public var isEnabled: Bool {
        backend.status == .enabled
    }

    public var requiresApproval: Bool {
        backend.status == .requiresApproval
    }

    public func setEnabled(_ enabled: Bool) throws {
        let current = backend.status
        if enabled {
            guard current != .enabled else { return }
            do {
                try backend.register()
                BSLog.system.info("Registered Jiest for launch at login.")
            } catch {
                BSLog.system.error("Failed to enable launch at login: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        } else {
            guard current == .enabled || current == .requiresApproval else { return }
            do {
                try backend.unregister()
                BSLog.system.info("Unregistered Jiest from launch at login.")
            } catch {
                BSLog.system.error("Failed to disable launch at login: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
    }
}
