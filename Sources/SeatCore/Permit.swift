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
    /// Called only after the epoch matched. Throws when the action was revoked, its deadline
    /// passed or the human's focus no longer allows it; otherwise counts one posted event.
    func authorizeEvent(deadline: Moment) throws(ActionError)
}

/// Whether a stop has come since a permit was minted. It gives no authority. It reads one number and never
/// waits for the engine, so ask it directly before an event that was authorized some time ago.
public struct StopCheck: Sendable {
    fileprivate let epoch: UInt64
    fileprivate let validity: any PermitValidity

    public var isStopped: Bool { validity.currentEpoch != epoch }
}

/// Authority for one action of one seat in one window. Only the engine mints permits; a
/// backend receives one borrowed for the duration of `perform` and cannot keep it.
public struct ActionPermit: ~Copyable, Sendable {
    public let seat: SeatID
    public let window: WindowRef
    public let guardPlan: HumanGuard.Plan
    public let epoch: UInt64
    public let deadline: Moment
    private let validity: any PermitValidity

    @_spi(PermitMint) public init(
        seat: SeatID, window: WindowRef, guardPlan: HumanGuard.Plan, epoch: UInt64, deadline: Moment,
        validity: any PermitValidity
    ) {
        self.seat = seat
        self.window = window
        self.guardPlan = guardPlan
        self.epoch = epoch
        self.deadline = deadline
        self.validity = validity
    }

    /// For a backend that has to look again between `authorize()` and its event. Unlike the permit it can be
    /// kept for the call that posts the event.
    public var stopCheck: StopCheck { StopCheck(epoch: epoch, validity: validity) }

    /// Call before every posted event. The stop epoch is compared first.
    public func authorize() throws(ActionError) {
        guard validity.currentEpoch == epoch else { throw .stopped }
        try validity.authorizeEvent(deadline: deadline)
    }
}
