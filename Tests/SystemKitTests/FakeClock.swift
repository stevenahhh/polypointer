import SeatCore
import Synchronization
@testable import SystemKit

final class FakeClock: EngineClock {
    private struct State {
        var now = Moment(sinceOrigin: .zero)
        var sleepers: [UInt64: (deadline: Moment, outcome: OneShot<Bool>)] = [:]
        var cancelled: Set<UInt64> = []
        var nextID: UInt64 = 0
        var watchers: [(holds: @Sendable ([Moment]) -> Bool, ready: OneShot<Void>)] = []
    }

    private let state = Mutex(State())

    var now: Moment { state.withLock { $0.now } }
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func sleep(until deadline: Moment) async throws {
        let outcome = OneShot<Bool>()
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        let woke = await withTaskCancellationHandler {
            let ready: [OneShot<Void>] = state.withLock { state in
                if state.cancelled.remove(id) != nil {
                    outcome.settle(false)
                } else if deadline <= state.now {
                    outcome.settle(true)
                } else {
                    state.sleepers[id] = (deadline, outcome)
                    let deadlines = state.sleepers.values.map(\.deadline)
                    defer { state.watchers.removeAll { $0.holds(deadlines) } }
                    return state.watchers.filter { $0.holds(deadlines) }.map(\.ready)
                }
                return []
            }
            for watcher in ready { watcher.settle(()) }
            return await outcome.wait()
        } onCancel: {
            state.withLock { state in
                let sleeper = state.sleepers.removeValue(forKey: id)
                if sleeper == nil { state.cancelled.insert(id) }
                return sleeper?.outcome
            }?.settle(false)
        }
        if !woke { throw CancellationError() }
    }

    /// Returns once at least `count` timers are pending.
    func waitForSleepers(_ count: Int) async throws {
        try await wait { $0.count >= count }
    }

    /// Returns once a timer that fires `delay` from now is pending.
    func waitForSleeper(in delay: Duration) async throws {
        let deadline = now + delay
        try await wait { $0.contains(deadline) }
    }

    private func wait(until holds: @escaping @Sendable ([Moment]) -> Bool) async throws {
        let ready = OneShot<Void>()
        state.withLock { state in
            if holds(state.sleepers.values.map(\.deadline)) { ready.settle(()) } else { state.watchers.append((holds, ready)) }
        }
        try await within { await ready.wait() }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now + duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.outcome)
        }
        for outcome in due { outcome.settle(true) }
    }

    /// Lets one timer after the other fire, each as soon as it is pending.
    func advance(through delays: [Duration]) async throws {
        for delay in delays {
            try await waitForSleeper(in: delay)
            advance(by: delay)
        }
    }
}
