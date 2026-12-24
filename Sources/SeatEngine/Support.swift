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

final class KindSet: Sendable {
    private let kinds = Mutex<Set<BackendKind>>([])

    func insert(_ kind: BackendKind) { kinds.withLock { _ = $0.insert(kind) } }

    var value: Set<BackendKind> { kinds.withLock { $0 } }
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
