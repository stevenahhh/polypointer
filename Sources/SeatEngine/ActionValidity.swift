import SeatCore
import Synchronization

/// The engine's stop counter. "Stop all" advances it, which invalidates every live permit, on any thread
/// and whatever the engine is doing.
final class StopEpoch: Sendable {
    let running = RunningActions()
    private let value = Atomic<UInt64>(0)
    private struct State {
        /// Stops that have advanced the counter and have not reached the engine yet, by their epoch.
        var waiting: [UInt64: StopCause] = [:]
        /// Of the first stop since the last resume. It is the one that everybody is told.
        var first: StopCause?
    }

    private let state = Mutex(State())

    var current: UInt64 { value.load(ordering: .acquiring) }

    @discardableResult func advance() -> UInt64 {
        value.add(1, ordering: .acquiringAndReleasing).newValue
    }

    /// Advances for a stop that the engine hears of later. Whoever sees the new epoch finds the cause here.
    func request(_ cause: StopCause) -> UInt64 {
        let epoch = state.withLock { state in
            let epoch = advance()
            state.waiting[epoch] = cause
            state.first = state.first ?? cause
            return epoch
        }
        running.endAll(for: cause)
        return epoch
    }

    /// Advances for a stop that the engine finds itself.
    func advance(for cause: StopCause) -> UInt64 {
        state.withLock { state in
            state.first = state.first ?? cause
            return advance()
        }
    }

    /// False when a stop came after `epoch`. A stop on another thread comes before this or after it, never in
    /// the middle.
    func resume(since epoch: UInt64) -> Bool {
        state.withLock { state in
            guard current == epoch else { return false }
            state.first = nil
            return true
        }
    }

    func arrived(_ epoch: UInt64) { state.withLock { _ = $0.waiting.removeValue(forKey: epoch) } }

    /// The cause of the first stop that is on its way.
    var requested: StopCause? { state.withLock { state in state.waiting.min { $0.key < $1.key }?.value } }

    var first: StopCause? { state.withLock { $0.first } }

    func unseen(since epoch: UInt64) -> StopCause? { state.withLock { current > epoch ? $0.first : nil } }
}

/// What one action's permit checks before each event: whether the action was sealed, the
/// deadline and whether the chosen guard plan fitted the human's focus ever since the action was
/// admitted. It counts the events it authorized under the same lock as the seal, so a count read
/// after `seal` is final.
final class ActionValidity: PermitValidity {
    private struct Admission {
        let mark: HumanFocusMark
        let fits: @Sendable (Proximity) -> Bool
    }

    private struct State {
        var sealed: ActionError?
        var cause: StopCause?
        var admission: Admission?
        var focusLoss: StopCause?
        /// Why the first event since the admission was refused. Every later event is refused too.
        var refusal: ActionError?
        var events = 0
        /// How many events were authorized, and the last of them that was given back. Only an event that was not given back yet can be.
        var authorized = 0
        var lastReturned = 0
    }

    let epoch: UInt64
    let stopSignal = StopSignal()
    private let stop: StopEpoch
    private let clock: any EngineClock
    private let focus: any HumanFocusSource
    private let window: WindowRef
    private let state = Mutex(State())

    init(stop: StopEpoch, epoch: UInt64, clock: any EngineClock, focus: any HumanFocusSource, window: WindowRef) {
        self.stop = stop
        self.epoch = epoch
        self.clock = clock
        self.focus = focus
        self.window = window
    }

    /// Read by the permit before every event. When the epoch moved, the permit refuses the event
    /// itself, so that refusal is noted here.
    var currentEpoch: UInt64 {
        let current = stop.current
        if current != epoch { state.withLock { $0.refusal = $0.refusal ?? .stopped } }
        return current
    }

    /// Admits the dispatch about to start. `mark` is from the focus read that chose the guard plan,
    /// so no change after that read goes unjudged. What an earlier backend was refused no longer counts.
    func arm(since mark: HumanFocusMark, fits: @escaping @Sendable (Proximity) -> Bool) {
        state.withLock { state in
            state.admission = Admission(mark: mark, fits: fits)
            state.focusLoss = nil
            state.refusal = nil
        }
    }

    func authorizeEvent(deadline: Moment, unless refusal: ActionError?) throws(ActionError) {
        let expired = clock.now >= deadline
        guard let admission = state.withLock({ $0.admission }) else { throw .stopped }
        let loss = focusLoss(since: admission)
        try state.withLock { state throws(ActionError) in
            if let earlier = state.refusal ?? state.sealed ?? (expired ? .deadline : nil) {
                state.refusal = earlier
                throw earlier
            }
            if let loss {
                state.focusLoss = loss
                state.refusal = .stopped
                throw .stopped
            }
            if let refusal {
                state.refusal = refusal
                throw refusal
            }
            state.events += 1
            state.authorized += 1
        }
    }

    /// Once for each authorized event: a second call before another event was authorized does nothing, so no posted event is hidden.
    func returnUnusedEvent() {
        state.withLock { state in
            guard state.authorized > state.lastReturned, state.events > 0 else { return }
            state.lastReturned = state.authorized
            state.events -= 1
        }
    }

    private func focusLoss(since admission: Admission) -> StopCause? {
        let seen = Set(focus.trail(since: admission.mark).focuses.map { Proximity(target: window, humanFocus: $0) })
        guard seen.allSatisfy({ $0.map(admission.fits) ?? true }) else { return .humanTookFocus }
        return seen.contains(nil) ? .humanFocusUnknown : nil
    }

    /// Refuses every later event with `error`; the first seal wins.
    func seal(_ error: ActionError) { for tell in seal(error, cause: nil) { tell() } }

    /// Ends the action before its time and returns who has to be told. The first cause counts.
    func end(for cause: StopCause) -> [@Sendable () -> Void] {
        seal(cause.isForEveryone ? .stopped : .deadline, cause: cause)
    }

    private func seal(_ error: ActionError, cause: StopCause?) -> [@Sendable () -> Void] {
        state.withLock { state in
            state.sealed = state.sealed ?? error
            state.cause = state.cause ?? cause
        }
        return stopSignal.raiseSilently()
    }

    /// Set on any thread, also before the engine hears of it.
    var cause: StopCause? { state.withLock { $0.cause } }

    var focusLoss: StopCause? { state.withLock { $0.focusLoss } }

    var refusal: ActionError? { state.withLock { $0.refusal } }

    var eventsPosted: Int { state.withLock { $0.events } }
}
