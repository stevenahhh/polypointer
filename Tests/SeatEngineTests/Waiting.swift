import SeatCore
import Synchronization
@testable import SeatEngine

/// A one-shot event that any number of tasks can await.
final class Signal: Sendable {
    private let state = Mutex<(fired: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func fire() {
        let waiters = state.withLock { state in
            state.fired = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    var hasFired: Bool { state.withLock { $0.fired } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let fired = state.withLock { state in
                if !state.fired { state.waiters.append(continuation) }
                return state.fired
            }
            if fired { continuation.resume() }
        }
    }
}

struct TimedOut: Error {}

/// Bounds a test await, even when the operation ignores cancellation: the operation runs in its
/// own task and is abandoned at the limit, and `TimedOut` fails the test. Real time is only the
/// safety limit; no test relies on it passing.
func within<T: Sendable>(
    _ seconds: Int = 10, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let arbiter = Arbiter<Result<T, any Error>>()
    let work = Task {
        do { arbiter.settle(.success(try await operation())) } catch { arbiter.settle(.failure(error)) }
    }
    let timer = Task {
        guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
        arbiter.settle(.failure(TimedOut()))
    }
    let result = await arbiter.wait()
    timer.cancel()
    if case .failure(let error) = result, error is TimedOut { work.cancel() }
    return try result.get()
}

func wait(_ signal: Signal) async throws { try await within { await signal.wait() } }

func value(_ task: Task<ActionReceipt, any Error>) async throws -> ActionReceipt {
    try await within { try await task.value }
}
