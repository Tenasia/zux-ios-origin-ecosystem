import Foundation
import Observation
import ServiceManagement
import os

/// The part of `SMAppService` that Orbit uses, so tests never register a real login item.
public protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

/// Launch-at-login state. Nothing registers until `setEnabled(true)` is called by an explicit user action.
@MainActor @Observable
public final class LoginItem {
    public private(set) var status: SMAppService.Status
    public private(set) var error: String?
    @ObservationIgnored private let service: LoginItemService
    @ObservationIgnored private let log = Logger(subsystem: "com.tenasia.orbit", category: "login")

    public init(service: LoginItemService = SMAppService.mainApp) {
        self.service = service
        status = service.status
    }

    /// Registered, possibly still waiting for approval in System Settings.
    public var isOn: Bool { status == .enabled || status == .requiresApproval }

    public func refresh() { status = service.status }

    public func setEnabled(_ on: Bool) {
        error = nil
        do {
            if on, status != .enabled { try service.register(); log.notice("login item registered") }
            else if !on, isOn { try service.unregister(); log.notice("login item unregistered") }
        } catch {
            self.error = error.localizedDescription
            log.error("login item change failed: \(error.localizedDescription, privacy: .public)")
        }
        refresh()
        log.notice("login item status \(String(describing: self.status), privacy: .public)")
    }

    public static func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}
