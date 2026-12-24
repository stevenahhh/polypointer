import SeatCore

/// A window offered for lease, as described by the window catalog (never by the agent).
public struct LeaseCandidate: Hashable, Sendable {
    public let window: WindowRef
    public let bundleIdentifier: String?

    public init(window: WindowRef, bundleIdentifier: String?) {
        self.window = window
        self.bundleIdentifier = bundleIdentifier
    }
}

public enum SeatError: Error, Hashable, Sendable {
    case limitReached
}

public enum LeaseError: Error, Hashable, Sendable {
    case unknownSeat, seatBusy, denied, heldByAnotherSeat, cancelled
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
