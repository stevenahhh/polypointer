import ApplicationServices
import CoreGraphics

public enum Permission: Hashable, Sendable, CaseIterable {
    case accessibility, inputMonitoring, screenRecording
}

public struct Permissions: Sendable {
    private let check: @Sendable (Permission) -> Bool
    private let prompt: @Sendable (Permission) -> Bool

    public init() { self.init(check: Self.preflight, prompt: Self.requestFromSystem) }

    init(check: @escaping @Sendable (Permission) -> Bool, prompt: @escaping @Sendable (Permission) -> Bool) {
        self.check = check
        self.prompt = prompt
    }

    /// Never shows a system prompt.
    public func isGranted(_ permission: Permission) -> Bool { check(permission) }

    /// May show the system prompt. Call it only when the human asked to grant this permission.
    /// Returns whether it is granted now; the human usually answers later, in System Settings.
    @discardableResult
    public func request(_ permission: Permission) -> Bool { check(permission) || prompt(permission) }

    private static func preflight(_ permission: Permission) -> Bool {
        switch permission {
        case .accessibility: AXIsProcessTrusted()
        case .inputMonitoring: CGPreflightListenEventAccess()
        case .screenRecording: CGPreflightScreenCaptureAccess()
        }
    }

    private static func requestFromSystem(_ permission: Permission) -> Bool {
        switch permission {
        // The value of kAXTrustedCheckOptionPrompt, a global that Swift 6 rejects as shared mutable state.
        case .accessibility: AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .inputMonitoring: CGRequestListenEventAccess()
        case .screenRecording: CGRequestScreenCaptureAccess()
        }
    }
}
