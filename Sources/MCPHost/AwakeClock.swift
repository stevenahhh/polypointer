import SeatCore

/// Time during which the Mac was awake. For limits on how long a client may take: it cannot read while
/// the Mac sleeps, so a sleep must not use up its time.
public struct AwakeClock: EngineClock {
    private let origin = SuspendingClock.now

    public init() {}

    public var now: Moment { Moment(sinceOrigin: SuspendingClock.now - origin) }

    public func sleep(until deadline: Moment) async throws {
        try await Task.sleep(until: origin + deadline.sinceOrigin, clock: .suspending)
    }
}
