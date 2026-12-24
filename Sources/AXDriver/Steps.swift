import SeatCore
import Synchronization

/// One authorized step, from just before its authorization until its call returned. It either begins
/// to act or is dropped, never both.
final class Step: Sendable {
    fileprivate enum Phase { case waiting, acting, dropped }

    fileprivate let phase = Mutex(Phase.waiting)

    /// Call it directly before the step acts. False when the step was dropped and must not act.
    func beginActing() -> Bool {
        phase.withLock { phase in
            guard phase == .waiting else { return false }
            phase = .acting
            return true
        }
    }

    /// True when the step has not acted and never will.
    @discardableResult func drop() -> Bool {
        phase.withLock { phase in
            if phase == .waiting { phase = .dropped }
            return phase == .dropped
        }
    }
}

/// The steps that a release has to wait for.
final class StepsInFlight: Sendable {
    private struct Flight {
        var steps: [ObjectIdentifier: Step] = [:]
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let flights = Mutex<[SeatID: Flight]>([:])

    func start(for seat: SeatID) -> Step {
        let step = Step()
        flights.withLock { $0[seat, default: Flight()].steps[ObjectIdentifier(step)] = step }
        return step
    }

    /// The step returned, was refused or never ran. A second call for the same step does nothing.
    func finish(_ step: Step, for seat: SeatID) {
        let waiters: [CheckedContinuation<Void, Never>] = flights.withLock { flights in
            guard flights[seat]?.steps.removeValue(forKey: ObjectIdentifier(step)) != nil,
                  flights[seat]?.steps.isEmpty == true
            else { return [] }
            return flights.removeValue(forKey: seat)?.waiters ?? []
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Whether a release is waiting for this seat. For tests.
    func isReleasing(_ seat: SeatID) -> Bool { flights.withLock { $0[seat]?.waiters.isEmpty == false } }

    /// Drops what has not begun to act and returns when everything else has returned.
    func dropAndWait(for seat: SeatID) async {
        await withCheckedContinuation { continuation in
            let isIdle = flights.withLock { flights in
                guard let steps = flights[seat]?.steps, !steps.isEmpty else { return true }
                for step in steps.values { step.drop() }
                flights[seat]?.waiters.append(continuation)
                return false
            }
            if isIdle { continuation.resume() }
        }
    }
}
