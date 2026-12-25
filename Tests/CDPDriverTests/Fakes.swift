import CoreGraphics
import Foundation
@_spi(PermitMint) import SeatCore
import Synchronization
@testable import CDPDriver

final class FakeClock: EngineClock {
    private struct State {
        var now = Moment(sinceOrigin: .zero)
        var sleepers: [UInt64: (deadline: Moment, end: AsyncStream<Void>.Continuation)] = [:]
        var next: UInt64 = 0
        var watchers: [(due: Moment, end: AsyncStream<Void>.Continuation)] = []

        func hasSleeper(due: Moment) -> Bool { sleepers.values.contains { $0.deadline <= due } }
    }

    private let state = Mutex(State())

    var now: Moment { state.withLock { $0.now } }

    func sleep(until deadline: Moment) async throws {
        let (wakes, end) = AsyncStream.makeStream(of: Void.self)
        let id: UInt64? = state.withLock { state in
            guard deadline > state.now else { return nil }
            state.next += 1
            state.sleepers[state.next] = (deadline, end)
            return state.next
        }
        guard let id else { return }
        let ready = state.withLock { state in
            let ready = state.watchers.filter { deadline <= $0.due }
            state.watchers.removeAll { deadline <= $0.due }
            return ready
        }
        for watcher in ready { watcher.end.finish() }
        for await _ in wakes {}
        state.withLock { $0.sleepers[id] = nil }
        try Task.checkCancellation()
    }

    /// Returns once somebody waits for a moment that is at most `duration` away.
    func waitForSleeper(dueWithin duration: Duration) async {
        let (reached, end) = AsyncStream.makeStream(of: Void.self)
        let isReached = state.withLock { state in
            let due = state.now + duration
            if state.hasSleeper(due: due) { return true }
            state.watchers.append((due, end))
            return false
        }
        if isReached { return }
        for await _ in reached {}
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now + duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.end)
        }
        for sleeper in due { sleeper.finish() }
    }
}

/// A one-shot event that any number of tasks can await.
final class Signal: Sendable {
    private let state = Mutex<(fired: Bool, waiters: [AsyncStream<Void>.Continuation])>((false, []))

    func fire() {
        let waiters = state.withLock { state in
            state.fired = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.finish() }
    }

    func wait() async {
        let (fired, waiter) = AsyncStream.makeStream(of: Void.self)
        let isFired = state.withLock { state in
            if !state.fired { state.waiters.append(waiter) }
            return state.fired
        }
        if isFired { return }
        for await _ in fired {}
    }
}

struct TimedOut: Error {}

/// Bounds a test await, even when the operation ignores cancellation. Real time is only the safety
/// limit; no test relies on it passing.
func within<T: Sendable>(_ seconds: Int = 10, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let (results, finish) = AsyncStream.makeStream(of: Result<T, any Error>.self, bufferingPolicy: .bufferingOldest(1))
    let work = Task {
        do { finish.yield(.success(try await operation())) } catch { finish.yield(.failure(error)) }
    }
    let timer = Task {
        guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
        finish.yield(.failure(TimedOut()))
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    for await result in results { return try result.get() }
    throw TimedOut()
}

enum Fixture {
    static let window = WindowRef(pid: getpid(), windowID: 41)
    static let seat = SeatID(slot: 0, serial: 1)
    static let otherSeat = SeatID(slot: 1, serial: 2)
    static let frame = CGRect(x: 100, y: 50, width: 800, height: 700)
    static let point = Target.point(WindowPoint(x: 60, y: 130))
    static let farPoint = Target.point(WindowPoint(x: 400, y: 300))
    static let endpoint = BrowserEndpoint(
        activePortFile: Data("9222\n/devtools/browser/0a1b2c3d-0000-4000-8000-0123456789ab".utf8)
    )!
    static let allGo = BrowserVerdicts(launch: .go, coveredDrag: .go, sameSiteFrame: .go, crossOriginFrame: .go)
    static let dragOnly = BrowserVerdicts(launch: .go, coveredDrag: .go)
}
