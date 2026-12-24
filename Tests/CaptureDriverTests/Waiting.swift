import Synchronization

struct TimedOut: Error {}

/// Fires once and stays fired.
final class Signal: Sendable {
    private struct State {
        var fired = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var hasFired: Bool { state.withLock { $0.fired } }

    func fire() {
        let waiters = state.withLock { state in
            state.fired = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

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

/// Bounds a test await even when the operation ignores cancellation. No test relies on this time passing.
func within<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let (results, result) = AsyncStream.makeStream(of: Result<T, any Error>.self, bufferingPolicy: .bufferingOldest(1))
    let work = Task {
        do { result.yield(.success(try await operation())) } catch { result.yield(.failure(error)) }
    }
    let timer = Task {
        guard (try? await Task.sleep(for: .seconds(10))) != nil else { return }
        result.yield(.failure(TimedOut()))
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    for await first in results { return try first.get() }
    throw CancellationError()
}

final class Arrivals: Sendable {
    private let missing: Mutex<Int>
    private let complete: Signal

    init(_ count: Int, _ complete: Signal) {
        missing = Mutex(count)
        self.complete = complete
    }

    func arrive() {
        let left = missing.withLock { missing in
            missing -= 1
            return missing
        }
        if left == 0 { complete.fire() }
    }
}
