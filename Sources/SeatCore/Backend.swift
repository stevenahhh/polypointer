public enum BackendKind: String, Hashable, Sendable, CaseIterable {
    case cdp, accessibility, processEvents, pointerTakeover
}

/// Where the leased window sits relative to the human's key window.
public enum Proximity: Hashable, Sendable {
    case otherApp, sameApp, sameWindow

    /// Nil when the target may be the human's key window but that is not known.
    public init?(target: WindowRef, humanFocus: HumanFocus) {
        switch humanFocus {
        case .window(target): self = .sameWindow
        case .unknown(frontApp: nil), .unknown(frontApp: target.pid): return nil
        default: self = target.pid == humanFocus.frontApp ? .sameApp : .otherApp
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
    /// The window is a tab that is not selected.
    case tabNotSelected
    /// The element is in the tab bar of the window, which only the person uses.
    case tabBar
    /// The window cannot be told apart from another one of its app.
    case ambiguousWindow
    /// The element is there, but the texts that tell which item it is about are not the ones the driver
    /// last gave for it, or could not be read.
    case surroundingsChanged
    /// Too much time passed between the last look at the target and the event, for whatever reason.
    case lookTooOld
    /// The permit asks for unchanged texts, and the driver did not compare them. The permit says this.
    case textsNotCompared
    /// The app would carry out the command in another of its windows, its key or main one, or it may.
    case commandGoesElsewhere
    /// An event at the place of the target would reach another control, or that cannot be told.
    case otherControl
    /// An earlier click there showed no effect, as when a view takes no clicks while its app is in the background.
    case ignoresBackgroundClicks
    /// At the time of an earlier event into this app, the app in front or the order of the windows changed.
    case clicksDisturbedPerson
    /// The app needs too long to tell all elements of the window, so the element could not be checked.
    case windowTooLarge
    /// The app gave no usable answer in time, so the element could not be checked. It can later.
    case noAnswer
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
    /// A cheap, synchronous capability check; nil means "cannot try this". The engine also calls
    /// it from inside `permit.authorize(texts:)`, on the thread that called it, while this
    /// backend's own `perform` is running and the human's focus has moved. So it must be safe to
    /// reenter then: hold no lock across `authorize(texts:)` that `offer` takes, and never wait here for
    /// `perform`, for `releaseAll` or for the executor they run on. The engine also asks on its own
    /// executor, where such a wait would hold up a stop.
    func offer(_ intent: Intent, context: OfferContext) -> Offer?
    /// Call `permit.authorize(texts:)` before every posted event. Throw `notDispatched` only
    /// when nothing reached the target.
    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery
    /// Releases every button, key or gesture this backend still holds for the seat. Must be
    /// idempotent and return promptly. An event that was authorized before this call is posted
    /// before the release starts or is dropped: the engine would take input posted later for
    /// released. The engine never overlaps two releases of one backend for one seat: a later one
    /// joins the call still running, and until that call returns the seat gets no new action on
    /// this backend. Different backends and seats release independently. The engine bounds the wait
    /// and quarantines the window when a release does not return.
    func releaseAll(seat: SeatID) async
}
