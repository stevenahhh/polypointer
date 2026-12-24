/// Ordered so that `max` raises: an agent's declared risk can only raise the level.
public enum RiskLevel: Int, Comparable, Hashable, Sendable {
    case safe, unclassified, risky

    public static func < (lhs: RiskLevel, rhs: RiskLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum ConfirmationReason: Hashable, Sendable {
    case risk(RiskLevel)
    case pointerTakeover
}

public struct ConfirmationRequest: Hashable, Sendable {
    public let seat: SeatID
    public let window: WindowRef
    public let intent: IntentKind
    public let reason: ConfirmationReason

    public init(seat: SeatID, window: WindowRef, intent: IntentKind, reason: ConfirmationReason) {
        self.seat = seat
        self.window = window
        self.intent = intent
        self.reason = reason
    }
}

public enum ConfirmationAnswer: Hashable, Sendable {
    case approved, denied
}

/// The engine's policy hook for risky actions and pointer takeover.
public protocol ConfirmationGate: Sendable {
    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer
}

/// The human-facing prompt; an implementation accepts only hardware input.
public protocol ConfirmationPrompt: Sendable {
    func ask(_ request: ConfirmationRequest) async -> ConfirmationAnswer
}
