import Synchronization
import Testing

struct TimedOut: Error {}

/// A `Mutex` that closures can capture.
final class Shared<Value: Sendable>: Sendable {
    private let box: Mutex<Value>

    init(_ value: Value) { box = Mutex(value) }

    var value: Value { box.withLock { $0 } }
    func set(_ value: Value) { box.withLock { $0 = value } }
}

/// Gives way until `holds`. The limit only turns a hang into a failure.
@MainActor
func eventually(
    _ what: Comment, at location: SourceLocation = #_sourceLocation, _ holds: @MainActor () async throws -> Bool
) async throws {
    let limit = SuspendingClock.now + .seconds(15)
    while try await !holds() {
        guard SuspendingClock.now < limit else {
            Issue.record(what, sourceLocation: location)
            throw TimedOut()
        }
        await Task.yield()
    }
}
