import SeatCore
import Synchronization

/// Time moves only through `advance`. A sleep whose deadline has passed returns at once.
final class FakeClock: EngineClock {
    private struct State {
        var now = Moment(sinceOrigin: .zero)
        var sleepers: [(deadline: Moment, woken: Signal)] = []
        var readsUntilHook = 0
        var hook: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())
    private let firstSleeper = Signal()

    var now: Moment {
        let (now, hook) = state.withLock { state in
            state.readsUntilHook -= 1
            return (state.now, state.readsUntilHook == 0 ? state.hook : nil)
        }
        hook?()
        return now
    }

    /// Runs `hook` once, during the given read of the time from now on, after its answer was taken.
    func duringRead(_ number: Int, _ hook: @escaping @Sendable () -> Void) {
        state.withLock { ($0.readsUntilHook, $0.hook) = (number, hook) }
    }

    func waitForSleeper() async throws { try await within { await self.firstSleeper.wait() } }

    func sleep(until deadline: Moment) async throws {
        let woken = Signal()
        state.withLock { state in
            if deadline <= state.now { woken.fire() } else { state.sleepers.append((deadline, woken)) }
        }
        firstSleeper.fire()
        await withTaskCancellationHandler { await woken.wait() } onCancel: { woken.fire() }
        try Task.checkCancellation()
    }

    /// Without `wakingSleepers`, time has passed but no timer got to run yet.
    func advance(by duration: Duration, wakingSleepers: Bool = true) {
        let due = state.withLock { state in
            state.now = state.now + duration
            guard wakingSleepers else { return [(deadline: Moment, woken: Signal)]() }
            let now = state.now
            defer { state.sleepers.removeAll { $0.deadline <= now } }
            return state.sleepers.filter { $0.deadline <= now }
        }
        for sleeper in due { sleeper.woken.fire() }
    }
}
