import SeatCore

/// A window offered for lease, as described by the window catalog (never by the agent).
public struct LeaseCandidate: Hashable, Sendable {
    public let window: WindowRef
    public let bundleIdentifier: String?
    /// Windows that are tabs of the same window. Only one of them is ever selected, so two agents with
    /// two of them could act only in turns that the person's hand decides.
    public let otherTabs: Set<WindowRef>

    public init(window: WindowRef, bundleIdentifier: String?, otherTabs: Set<WindowRef> = []) {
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
    /// Another seat holds another tab of the same window.
    case otherTabHeld
    /// The window has no bundle identifier, so it cannot be checked against the deny list.
    case unidentifiedApp
    /// Input in this window could not be confirmed released; it stays out of leasing until it closes.
    case inputNotReleased
}

public enum SeatClosure: Hashable, Sendable {
    /// `unreleased` names backends whose input in the seat's window was not confirmed released;
    /// the window then stays out of leasing until it closes.
    case closed(unreleased: Set<BackendKind>)
    case alreadyClosed
}
