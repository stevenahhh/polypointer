import AppKit
import ApplicationServices

enum Permission: Hashable, Sendable, CaseIterable {
    case accessibility, screenRecording

    var name: Message {
        switch self {
        case .accessibility: .permissionAccessibility
        case .screenRecording: .permissionScreenRecording
        }
    }
}

@MainActor
protocol PermissionAccess: AnyObject {
    func isGranted(_ permission: Permission) -> Bool
    func request(_ permission: Permission)
    func openSettings(_ permission: Permission)
}

/// The permissions of the start page, which alone asks for them.
@MainActor
public final class PermissionCenter {
    struct Row: Equatable {
        let permission: Permission
        let isGranted: Bool
    }

    private let access: any PermissionAccess
    private var requested: Set<Permission> = []
    var onChange: (@MainActor () -> Void)?

    init(access: any PermissionAccess) { self.access = access }

    var rows: [Row] {
        Permission.allCases.map { Row(permission: $0, isGranted: access.isGranted($0)) }
    }

    var missing: [Permission] { rows.filter { !$0.isGranted }.map(\.permission) }

    /// Opens the list in System Settings, where alone it can be allowed. The first time the system also has to be
    /// asked, because the app is not in that list before.
    func request(_ permission: Permission) {
        guard !access.isGranted(permission) else { return }
        if requested.insert(permission).inserted { access.request(permission) }
        access.openSettings(permission)
    }
}

final class SystemPermissionAccess: PermissionAccess {
    func isGranted(_ permission: Permission) -> Bool {
        switch permission {
        case .accessibility: AXIsProcessTrusted()
        case .screenRecording: CGPreflightScreenCaptureAccess()
        }
    }

    func request(_ permission: Permission) {
        switch permission {
        // The literal is the value of `kAXTrustedCheckOptionPrompt`, a global that Swift 6 rejects.
        case .accessibility: _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .screenRecording: _ = CGRequestScreenCaptureAccess()
        }
    }

    func openSettings(_ permission: Permission) {
        let pane = switch permission {
        case .accessibility: "Privacy_Accessibility"
        case .screenRecording: "Privacy_ScreenCapture"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
