public enum BackendKind: String, Hashable, Sendable, CaseIterable {
    case cdp, accessibility, processEvents, pointerTakeover
}

/// Where the leased window sits relative to the human's key window.
public enum Proximity: Hashable, Sendable {
    case otherApp, sameApp, sameWindow

    public init(target: WindowRef, humanKeyWindow: WindowRef?) {
        if target == humanKeyWindow {
            self = .sameWindow
        } else if target.pid == humanKeyWindow?.pid {
            self = .sameApp
        } else {
            self = .otherApp
        }
    }
}

/// Something of the human's that a backend would change while it acts.
public enum Disturbance: Hashable, Sendable, CaseIterable {
    case keyWindow, activation, windowOrder, systemCursor
}

/// A backend's statement that it can try an intent, and what it would disturb.
public struct Offer: Hashable, Sendable {
    public let disturbances: Set<Disturbance>

    public init(disturbances: Set<Disturbance> = []) { self.disturbances = disturbances }
}

public struct OfferContext: Hashable, Sendable {
    public let seat: SeatID
    public let window: WindowRef
    public let proximity: Proximity

    public init(seat: SeatID, window: WindowRef, proximity: Proximity) {
        self.seat = seat
        self.window = window
        self.proximity = proximity
    }
}

/// What a backend saw after acting. Never put typed text or key identities in it.
public struct Observation: Hashable, Sendable, CustomStringConvertible {
    public let summary: String

    public init(_ summary: String) { self.summary = summary }

    public var description: String { summary }
}

public enum Proof: Hashable, Sendable {
    /// The post-condition from the architecture contract was read back and holds.
    case verified(Observation)
    /// The input was delivered but the effect could not be proven.
    case unverified(Observation)
}

public struct Delivery: Hashable, Sendable {
    public let proof: Proof
    public let guardReport: HumanGuard.Report

    public init(proof: Proof, guardReport: HumanGuard.Report) {
        self.proof = proof
        self.guardReport = guardReport
    }
}

public enum NotDispatchedReason: Hashable, Sendable {
    case unsupported, staleElement, permissionMissing, humanPresent, leaseLost
}

public enum ActionError: Error, Hashable, Sendable {
    /// Nothing reached the target; the engine may try the next backend.
    case notDispatched(NotDispatchedReason)
    /// Input may have reached the target; the engine never retries the action.
    case dispatchedUnverified(Observation)
    case stopped
    case deadline
}

/// A route that delivers intents. Only the engine calls it.
public protocol InputBackend: Sendable {
    var kind: BackendKind { get }
    /// A cheap, synchronous capability check; nil means "cannot try this".
    func offer(_ intent: Intent, context: OfferContext) -> Offer?
    /// Call `permit.authorize()` before every posted event. Throw `notDispatched` only
    /// when nothing reached the target.
    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery
    /// Releases every button, key or gesture this backend still holds for the seat.
    /// Must return promptly; the engine bounds the wait and reports a backend that does not.
    func releaseAll(seat: SeatID) async
}

/// The human's current key window, kept current by observers (no polling).
public protocol HumanFocusSource: Sendable {
    var humanKeyWindow: WindowRef? { get }
}
