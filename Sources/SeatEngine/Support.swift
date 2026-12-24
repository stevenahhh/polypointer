import SeatCore
import Synchronization

/// One-shot rendezvous: the first `settle` wins, whether it comes before or after `wait`.
final class Arbiter<T: Sendable>: Sendable {
    private enum State {
        case idle
        case waiting(CheckedContinuation<T, Never>)
        case settled(T)
        case done
    }

    private let state = Mutex<State>(.idle)

    func settle(_ value: T) {
        let waiter: CheckedContinuation<T, Never>? = state.withLock { state in
            switch state {
            case .idle:
                state = .settled(value)
                return nil
            case .waiting(let continuation):
                state = .done
                return continuation
            case .settled, .done:
                return nil
            }
        }
        waiter?.resume(returning: value)
    }

    func wait() async -> T {
        await withCheckedContinuation { continuation in
            let ready: T? = state.withLock { state in
                if case .settled(let value) = state {
                    state = .done
                    return value
                }
                state = .waiting(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// The engine's stop counter. "Stop all" advances it, which invalidates every live permit.
final class StopEpoch: Sendable {
    private let value = Atomic<UInt64>(0)

    var current: UInt64 { value.load(ordering: .acquiring) }

    @discardableResult func advance() -> UInt64 {
        value.add(1, ordering: .acquiringAndReleasing).newValue
    }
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
        var admission: Admission?
        var focusLoss: StopCause?
        /// Why the first event since the admission was refused. Every later event is refused too.
        var refusal: ActionError?
        var events = 0
    }

    let epoch: UInt64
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

    func authorizeEvent(deadline: Moment) throws(ActionError) {
        let expired = clock.now >= deadline
        guard let admission = state.withLock({ $0.admission }) else { throw .stopped }
        let loss = focusLoss(since: admission)
        try state.withLock { state throws(ActionError) in
            if let refusal = state.refusal ?? state.sealed ?? (expired ? .deadline : nil) {
                state.refusal = refusal
                throw refusal
            }
            if let loss {
                state.focusLoss = loss
                state.refusal = .stopped
                throw .stopped
            }
            state.events += 1
        }
    }

    private func focusLoss(since admission: Admission) -> StopCause? {
        let seen = Set(focus.trail(since: admission.mark).focuses.map { Proximity(target: window, humanFocus: $0) })
        guard seen.allSatisfy({ $0.map(admission.fits) ?? true }) else { return .humanTookFocus }
        return seen.contains(nil) ? .humanFocusUnknown : nil
    }

    /// Refuses every later event with `error`; the first seal wins.
    func seal(_ error: ActionError) {
        state.withLock { state in
            if state.sealed == nil { state.sealed = error }
        }
    }

    var focusLoss: StopCause? { state.withLock { $0.focusLoss } }

    var refusal: ActionError? { state.withLock { $0.refusal } }

    var eventsPosted: Int { state.withLock { $0.events } }
}

final class CursorHub: Sendable {
    private struct State {
        var next: UInt64 = 0
        var subscribers: [UInt64: AsyncStream<CursorUpdate>.Continuation] = [:]
        var position: UInt64 = 0
    }

    private let state = Mutex(State())

    /// The position of the last event.
    var position: UInt64 { state.withLock { $0.position } }

    func subscribe() -> AsyncStream<CursorUpdate> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: CursorUpdate.self, bufferingPolicy: .bufferingNewest(256)
        )
        let id = state.withLock { state in
            state.next += 1
            state.subscribers[state.next] = continuation
            return state.next
        }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    /// Called only on the engine's executor, so updates reach every subscriber in order.
    func emit(_ event: CursorEvent) {
        let (update, subscribers) = state.withLock { state in
            state.position += 1
            return (CursorUpdate(position: state.position, event: event), Array(state.subscribers.values))
        }
        for subscriber in subscribers { subscriber.yield(update) }
    }
}

/// The production clock: monotonic time since the clock was created.
public struct SystemEngineClock: EngineClock {
    private let origin = ContinuousClock.now

    public init() {}

    public var now: Moment { Moment(sinceOrigin: ContinuousClock.now - origin) }

    public func sleep(until deadline: Moment) async throws {
        try await Task.sleep(until: origin + deadline.sinceOrigin, clock: .continuous)
    }
}
