@testable import SystemKit

struct TimedOut: Error {}

/// Bounds a test await even when the operation ignores cancellation: the operation is abandoned
/// at the limit and `TimedOut` fails the test. No test relies on this time passing.
func within<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let outcome = OneShot<Result<T, any Error>>()
    let work = Task {
        do { outcome.settle(.success(try await operation())) } catch { outcome.settle(.failure(error)) }
    }
    let timer = Task {
        guard (try? await Task.sleep(for: .seconds(10))) != nil else { return }
        outcome.settle(.failure(TimedOut()))
    }
    let result = await outcome.wait()
    timer.cancel()
    if case .failure(let error) = result, error is TimedOut { work.cancel() }
    return try result.get()
}

func value<T: Sendable>(_ task: Task<T, any Error>) async throws -> T { try await within { try await task.value } }

func laneError<T: Sendable>(_ task: Task<T, any Error>) async throws -> LaneError? {
    do {
        _ = try await value(task)
        return nil
    } catch let error as LaneError {
        return error
    }
}
