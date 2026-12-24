import Synchronization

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

/// The engine's stop counter. "Stop all" advances it, which invalidates every live permit.
public final class StopEpoch: Sendable {
    private let value = Atomic<UInt64>(0)

    @_spi(PermitMint) public init() {}

    public var current: UInt64 { value.load(ordering: .acquiring) }

    @_spi(PermitMint) @discardableResult public func advance() -> UInt64 {
        value.add(1, ordering: .acquiringAndReleasing).newValue
    }
}

/// Ends one permit when its action ends, so a backend that returns late cannot act.
@_spi(PermitMint) public final class PermitRevocation: Sendable {
    private let revoked = Atomic<Bool>(false)

    public init() {}

    public var isRevoked: Bool { revoked.load(ordering: .acquiring) }

    public func revoke() { revoked.store(true, ordering: .releasing) }
}

/// Authority for one action of one seat in one window. Only the engine mints permits; a
/// backend receives one borrowed for the duration of `perform` and cannot keep it.
public struct ActionPermit: ~Copyable, Sendable {
    public let seat: SeatID
    public let window: WindowRef
    public let guardPlan: HumanGuard.Plan
    public let epoch: UInt64
    public let deadline: Moment
    private let stop: StopEpoch
    private let revocation: PermitRevocation
    private let clock: any EngineClock

    @_spi(PermitMint) public init(
        seat: SeatID, window: WindowRef, guardPlan: HumanGuard.Plan, deadline: Moment,
        stop: StopEpoch, epoch: UInt64, revocation: PermitRevocation, clock: any EngineClock
    ) {
        self.seat = seat
        self.window = window
        self.guardPlan = guardPlan
        self.deadline = deadline
        self.stop = stop
        self.epoch = epoch
        self.revocation = revocation
        self.clock = clock
    }

    /// Call before every posted event. The stop epoch is compared first.
    public func authorize() throws(ActionError) {
        guard stop.current == epoch else { throw .stopped }
        guard !revocation.isRevoked, clock.now < deadline else { throw .deadline }
    }
}
