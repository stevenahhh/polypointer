import SeatCore

/// A window offered for lease, as described by the window catalog (never by the agent).
public struct LeaseCandidate: Hashable, Sendable {
    public let window: WindowRef
    public let bundleIdentifier: String?
    /// Windows that are tabs of the same window. Only one of them is ever selected, so two agents with
    /// two of them could act only in turns that the person's hand decides.
    public let otherTabs: Set<WindowRef>
    /// Tells this window from an earlier one with the same number, which is gone. Nil when that is not known; it
    /// then counts as the same window.
    public let identity: UInt64?

    public init(window: WindowRef, bundleIdentifier: String?, otherTabs: Set<WindowRef> = [], identity: UInt64? = nil) {
        self.identity = identity
        self.window = window
        self.bundleIdentifier = bundleIdentifier
        self.otherTabs = otherTabs
    }
}

public enum SeatError: Error, Hashable, Sendable {
    case limitReached
}

public enum LeaseError: Error, Hashable, Sendable {
    case unknownSeat, seatBusy, denied, heldByAnotherSeat, cancelled
    /// Agents are stopped, or were since the call began.
    case stopped
    /// Another seat holds another tab of the same window.
    case otherTabHeld
    /// The window has no bundle identifier, so it cannot be checked against the deny list.
    case unidentifiedApp
    /// A release of an earlier action in this window has not returned. It ends when that returns or the window is
    /// gone, as when its process ends. A closed window is not gone while its app keeps it.
    case inputNotReleased
}

public enum SeatClosure: Hashable, Sendable {
    /// `unreleased` names backends whose release has not returned. Until it does, the window of the action that it
    /// belongs to stays out of leasing, also when it closes. That can be one that the seat held before.
    case closed(unreleased: Set<BackendKind>)
    case alreadyClosed
}
