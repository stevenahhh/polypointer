import Synchronization

/// Wakes one waiting task when an app reports changes. Any number of them before it waits count as one.
final class Changes: Sendable {
    private let stream: AsyncStream<Void>
    private let changed: AsyncStream<Void>.Continuation
    private let subscription = Mutex<(any Sendable)?>(nil)

    init() { (stream, changed) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1)) }

    /// Subscribes unless that was done before.
    func subscribe(_ observe: (@escaping @Sendable () -> Void) throws -> any Sendable) rethrows {
        guard subscription.withLock({ $0 == nil }) else { return }
        let observation = try observe { [changed] in changed.yield() }
        subscription.withLock { $0 = observation }
    }

    /// False when `finish` was called or the task is cancelled.
    func next() async -> Bool {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next() != nil
    }

    func finish() { changed.finish() }
}
