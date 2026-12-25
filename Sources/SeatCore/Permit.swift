/// An instant on the engine's injected clock.
public struct Moment: Comparable, Hashable, Sendable {
    public let sinceOrigin: Duration

    public init(sinceOrigin: Duration) { self.sinceOrigin = sinceOrigin }

    public static func < (lhs: Moment, rhs: Moment) -> Bool { lhs.sinceOrigin < rhs.sinceOrigin }

    public static func + (lhs: Moment, rhs: Duration) -> Moment {
        Moment(sinceOrigin: lhs.sinceOrigin + rhs)
    }
}

public protocol EngineClock: Sendable {
    var now: Moment { get }
    /// Returns at `deadline`; throws `CancellationError` when the task is cancelled first.
    func sleep(until deadline: Moment) async throws
}

/// The engine's live view of one action, which a permit consults before every event.
public protocol PermitValidity: Sendable {
    /// The engine's stop epoch now; "stop all" advances it.
    var currentEpoch: UInt64 { get }
    /// Raised when the action ends before its time or is over, for whatever reason.
    var stopSignal: StopSignal { get }
    /// Called only after the epoch matched. Throws when the action was revoked, its deadline
    /// passed or the human's focus no longer allows it, and then `refusal` if there is one; otherwise counts one
    /// posted event.
    func authorizeEvent(deadline: Moment, unless refusal: ActionError?) throws(ActionError)
    /// The last authorized event was not posted after all: the backend looked again and stopped before it called the app.
    /// It no longer counts as posted.
    func returnUnusedEvent()
}

extension PermitValidity {
    /// A validity that does not count events has nothing to take back.
    public func returnUnusedEvent() {}
}

/// Whether a permit is void: because of a stop, quit, sleep, lock or another user, because the lease or the seat
/// ended, or because the action is over. It gives no authority. It never waits for the engine, so ask it
/// directly before an event that was authorized some time ago.
public struct StopCheck: Sendable {
    fileprivate let epoch: UInt64
    fileprivate let validity: any PermitValidity

    /// Never becomes false again.
    public var isStopped: Bool { validity.stopSignal.isRaised || validity.currentEpoch != epoch }

    /// For whoever holds input. Calls `tell` once when the permit becomes void, on the thread that ends it and
    /// before the engine hears of it; at once, on this thread, if it is void already. `tell` must return at once
    /// and wait for nothing, not even for a lock that is held while an event is posted: the other seats are told
    /// after it.
    public func whenStopped(_ tell: @escaping @Sendable () -> Void) -> StopWatch {
        let watch = StopWatch(validity.stopSignal, tell)
        if isStopped, watch.withdraw() { tell() }
        return watch
    }
}

/// What a driver says about the texts around the target before an event.
public enum TextsLook: Hashable, Sendable {
    /// They were read again under this permit, and are the ones the rating was given.
    case compared
    case notCompared
}

/// Authority for one action of one seat in one window. Only the engine mints permits; a
/// backend receives one borrowed for the duration of `perform` and cannot keep it.
public struct ActionPermit: ~Copyable, Sendable {
    public let seat: SeatID
    public let window: WindowRef
    public let guardPlan: HumanGuard.Plan
    public let epoch: UInt64
    public let deadline: Moment
    /// The driver compares the texts around the target right before the event, and stops when they changed or
    /// cannot be read. Set after an approval, and for a press that goes unasked by a word that saves something.
    public let textsMustBeUnchanged: Bool
    private let validity: any PermitValidity

    @_spi(PermitMint) public init(
        seat: SeatID, window: WindowRef, guardPlan: HumanGuard.Plan, epoch: UInt64, deadline: Moment,
        textsMustBeUnchanged: Bool, validity: any PermitValidity
    ) {
        self.seat = seat
        self.window = window
        self.guardPlan = guardPlan
        self.epoch = epoch
        self.deadline = deadline
        self.textsMustBeUnchanged = textsMustBeUnchanged
        self.validity = validity
    }

    /// For a backend that has to look again between `authorize(texts:)` and its event. Unlike the permit it can be
    /// kept for the call that posts the event.
    public var stopCheck: StopCheck { StopCheck(epoch: epoch, validity: validity) }

    /// Call before every posted event. The stop epoch is compared first. A driver that did not compare the texts
    /// gets no event when they must be unchanged, and has to say so: what it says is all the permit knows.
    public func authorize(texts: TextsLook) throws(ActionError) {
        guard validity.currentEpoch == epoch else { throw .stopped }
        let refusal = textsMustBeUnchanged && texts == .notCompared ? ActionError.notDispatched(.textsNotCompared) : nil
        try validity.authorizeEvent(deadline: deadline, unless: refusal)
    }

    /// For a backend that looked again after `authorize(texts:)` and stopped before it called the app. It is certain then that
    /// nothing was posted, so the receipt says that nothing was done and not that the action may have had an effect. Never call it
    /// when the app may have been asked.
    public func returnUnusedEvent() { validity.returnUnusedEvent() }
}
