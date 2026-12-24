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

    var currentEpoch: UInt64 { stop.current }

    /// Admits the dispatch about to start. `mark` is from the focus read that chose the guard plan,
    /// so no change after that read goes unjudged.
    func arm(since mark: HumanFocusMark, fits: @escaping @Sendable (Proximity) -> Bool) {
        state.withLock { $0.admission = Admission(mark: mark, fits: fits) }
    }

    func authorizeEvent(deadline: Moment) throws(ActionError) {
        let expired = clock.now >= deadline
        guard let admission = state.withLock({ $0.admission }) else { throw .stopped }
        let loss = focusLoss(since: admission)
        try state.withLock { state throws(ActionError) in
            if let sealed = state.sealed { throw sealed }
            if expired { throw .deadline }
            if let loss {
                state.focusLoss = loss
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

    var eventsPosted: Int { state.withLock { $0.events } }
}

final class CursorHub: Sendable {
    private let state = Mutex<(next: UInt64, subscribers: [UInt64: AsyncStream<CursorEvent>.Continuation])>(
        (0, [:])
    )

    func subscribe() -> AsyncStream<CursorEvent> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: CursorEvent.self, bufferingPolicy: .bufferingNewest(256)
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

    func emit(_ event: CursorEvent) {
        let subscribers = state.withLock { Array($0.subscribers.values) }
        for subscriber in subscribers { subscriber.yield(event) }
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
