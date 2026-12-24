import SeatCore

enum Raced<T: Sendable>: Sendable {
    case value(T)
    case timedOut
    case cancelled
}

/// Returns the first value any operation produces, or the deadline or the caller's cancellation if
/// that comes first. The operations run in their own tasks, which are cancelled and abandoned
/// afterwards, so one that ignores cancellation cannot hold the caller.
func race<T: Sendable>(
    until deadline: Moment?, on clock: any EngineClock, _ operations: (@Sendable () async -> T)...
) async -> Raced<T> {
    let (results, finish) = AsyncStream.makeStream(of: Raced<T>.self, bufferingPolicy: .bufferingOldest(1))
    var tasks = operations.map { operation in
        Task.detached { _ = finish.yield(.value(await operation())) }
    }
    if let deadline {
        tasks.append(Task.detached {
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            finish.yield(.timedOut)
        })
    }
    defer {
        for task in tasks { task.cancel() }
        finish.finish()
    }
    for await result in results { return result }
    return .cancelled
}
