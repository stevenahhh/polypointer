import SeatCore
import Synchronization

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
