import SeatCore

/// The production clock: monotonic time since the clock was created.
public struct SystemEngineClock: EngineClock {
    private let origin = ContinuousClock.now

    public init() {}

    public var now: Moment { Moment(sinceOrigin: ContinuousClock.now - origin) }

    public func sleep(until deadline: Moment) async throws {
        try await Task.sleep(until: origin + deadline.sinceOrigin, clock: .continuous)
    }
}
