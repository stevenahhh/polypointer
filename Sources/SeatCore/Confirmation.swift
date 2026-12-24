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
    /// The target as the risk classifier resolved it (for example a button label), shown to the human.
    public let label: String?
    /// The texts around the target, shown to the human with it.
    public let surroundings: Surroundings
    /// The human approved this action of the agent before, but the approval was not used, because the
    /// texts around the target had changed. The prompt can say why it appears again.
    public let textsChangedAfterApproval: Bool

    public init(
        seat: SeatID, window: WindowRef, intent: IntentKind, reason: ConfirmationReason, label: String?,
        surroundings: Surroundings = .unknown, textsChangedAfterApproval: Bool = false
    ) {
        self.seat = seat
        self.window = window
        self.intent = intent
        self.reason = reason
        self.label = label
        self.surroundings = surroundings
        self.textsChangedAfterApproval = textsChangedAfterApproval
    }
}

public enum ConfirmationAnswer: Hashable, Sendable {
    case approved, denied
}

/// The engine's policy hook for risky actions and pointer takeover.
public protocol ConfirmationGate: Sendable {
    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer
}

/// The human-facing prompt; an implementation refuses every input it can tell is not the human's.
public protocol ConfirmationPrompt: Sendable {
    func ask(_ request: ConfirmationRequest) async -> ConfirmationAnswer
}
