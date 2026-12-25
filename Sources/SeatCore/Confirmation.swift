/// Ordered so that `max` raises: an agent's declared risk can only raise the level.
public enum RiskLevel: Int, Comparable, Hashable, Sendable {
    case safe, unclassified, risky

    public static func < (lhs: RiskLevel, rhs: RiskLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

public enum ConfirmationReason: Hashable, Sendable {
    case risk(RiskLevel)
    case pointerTakeover
    /// Whether the agent may open plain links of this site on the page in its window without further questions. The answer
    /// ends with the lease, with a stop, and as soon as the window loads another page or this one again.
    case followLinks(site: String)
}

public struct ConfirmationRequest: Hashable, Sendable {
    public let seat: SeatID
    public let window: WindowRef
    public let intent: IntentKind
    public let reason: ConfirmationReason
    /// The target as the risk classifier resolved it (for example a button label), shown to the human.
    public let label: String?
    /// The names of everything the action sets off, the target first, when that is more than the target;
    /// otherwise empty. `label` then holds them in one line. A prompt shows these instead, each in a line of
    /// its own, since a line that is cut could hide one of them.
    public let names: [String]
    /// The texts around the target, shown to the human with it.
    public let surroundings: Surroundings
    /// Polypointer could not prove which control the action reaches, so even the name can be the wrong one.
    public let isNotProven: Bool
    /// The target has no name. `label` can still say which key is pressed.
    public let isUnnamed: Bool
    /// Always true when set, and no more than this: since the agent took this window, the human approved
    /// an action of this kind on a target with this name in it, and it was not carried out, because the
    /// texts around the target had changed. This request can be about another item. It is said once.
    public let textsChangedAfterApproval: Bool

    public init(
        seat: SeatID, window: WindowRef, intent: IntentKind, reason: ConfirmationReason, label: String?,
        names: [String] = [], surroundings: Surroundings = .unknown, isNotProven: Bool = false, isUnnamed: Bool = false,
        textsChangedAfterApproval: Bool = false
    ) {
        self.seat = seat
        self.window = window
        self.intent = intent
        self.reason = reason
        self.label = label
        self.names = names
        self.surroundings = surroundings
        self.isNotProven = isNotProven
        self.isUnnamed = isUnnamed
        self.textsChangedAfterApproval = textsChangedAfterApproval
    }
}

public enum ConfirmationAnswer: Hashable, Sendable {
    case approved, denied
    /// The human was not asked, because they denied the same a short time ago.
    case deniedBefore
}

/// The engine's policy hook for risky actions and pointer takeover.
public protocol ConfirmationGate: Sendable {
    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer
}

/// The human-facing prompt; an implementation refuses every input it can tell is not the human's.
public protocol ConfirmationPrompt: Sendable {
    func ask(_ request: ConfirmationRequest) async -> ConfirmationAnswer
}
