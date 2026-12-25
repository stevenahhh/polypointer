import Synchronization

struct TimedOut: Error {}

/// Bounds a test await even when the operation ignores cancellation. Real time is only the
/// safety limit; no test relies on it passing. It is long because the tests that draw pictures can hold
/// the main thread for a quarter of a minute.
func within<T: Sendable>(_ seconds: Int = 60, _ operation: @escaping @Sendable () async -> T) async throws -> T {
    let (results, continuation) = AsyncStream<T?>.makeStream()
    let work = Task { continuation.yield(await operation()) }
    let timer = Task {
        guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
        continuation.yield(nil)
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    for await result in results {
        guard let result else { break }
        return result
    }
    throw TimedOut()
}

/// Counts occurrences and lets a test wait for the n-th one.
final class Counter: Sendable {
    private let state = Mutex<(count: Int, waiters: [(Int, CheckedContinuation<Void, Never>)])>((0, []))

    var count: Int { state.withLock { $0.count } }

    func add() {
        let ready = state.withLock { state in
            state.count += 1
            let ready = state.waiters.filter { $0.0 <= state.count }
            state.waiters.removeAll { $0.0 <= state.count }
            return ready.map(\.1)
        }
        for waiter in ready { waiter.resume() }
    }

    func wait(for count: Int = 1) async throws {
        try await within {
            await withCheckedContinuation { continuation in
                let reached = self.state.withLock { state in
                    if state.count < count { state.waiters.append((count, continuation)) }
                    return state.count >= count
                }
                if reached { continuation.resume() }
            }
        }
    }
}
