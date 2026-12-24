import AppKit
import ApplicationServices

enum Permission: Hashable, Sendable, CaseIterable {
    case accessibility, screenRecording, inputMonitoring

    var name: Message {
        switch self {
        case .accessibility: .permissionAccessibility
        case .screenRecording: .permissionScreenRecording
        case .inputMonitoring: .permissionInputMonitoring
        }
    }
}

@MainActor
protocol PermissionAccess: AnyObject {
    func isGranted(_ permission: Permission) -> Bool
    func request(_ permission: Permission)
    func openSettings(_ permission: Permission)
}

/// The state behind the permission page. Input Monitoring exists here only while the second
/// mouse is enabled.
@MainActor
public final class PermissionCenter {
    struct Row: Equatable {
        let permission: Permission
        let isGranted: Bool
    }

    private let access: any PermissionAccess
    private var requested: Set<Permission> = []
    private var isSecondMouseEnabled = false
    var onChange: (@MainActor () -> Void)?

    init(access: any PermissionAccess) { self.access = access }

    /// Enabling the second mouse is the only thing that asks for Input Monitoring.
    public func setSecondMouseEnabled(_ enabled: Bool) {
        guard enabled != isSecondMouseEnabled else { return }
        isSecondMouseEnabled = enabled
        if enabled { request(.inputMonitoring) }
        onChange?()
    }

    var rows: [Row] {
        Permission.allCases.filter(isNeeded).map { Row(permission: $0, isGranted: access.isGranted($0)) }
    }

    var missing: [Permission] { rows.filter { !$0.isGranted }.map(\.permission) }

    /// Opens the list in System Settings, where alone it can be allowed. The first time the system also has to be
    /// asked, because the app is not in that list before.
    func request(_ permission: Permission) {
        guard isNeeded(permission), !access.isGranted(permission) else { return }
        if requested.insert(permission).inserted { access.request(permission) }
        access.openSettings(permission)
    }

    private func isNeeded(_ permission: Permission) -> Bool { permission != .inputMonitoring || isSecondMouseEnabled }
}

final class SystemPermissionAccess: PermissionAccess {
    func isGranted(_ permission: Permission) -> Bool {
        switch permission {
        case .accessibility: AXIsProcessTrusted()
        case .screenRecording: CGPreflightScreenCaptureAccess()
        case .inputMonitoring: CGPreflightListenEventAccess()
        }
    }

    func request(_ permission: Permission) {
        switch permission {
        // The literal is the value of `kAXTrustedCheckOptionPrompt`, a global that Swift 6 rejects.
        case .accessibility: _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .screenRecording: _ = CGRequestScreenCaptureAccess()
        case .inputMonitoring: _ = CGRequestListenEventAccess()
        }
    }

    func openSettings(_ permission: Permission) {
        let pane = switch permission {
        case .accessibility: "Privacy_Accessibility"
        case .screenRecording: "Privacy_ScreenCapture"
        case .inputMonitoring: "Privacy_ListenEvent"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
