import CoreGraphics
import SeatCore
import Synchronization
import SystemKit
@testable import GuardKit

/// Fires once; every wait before and after returns. Cancelling a wait fires it, so a time limit ends the test.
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

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let fired = state.withLock { state in
                    if !state.fired { state.waiters.append(continuation) }
                    return state.fired
                }
                if fired { continuation.resume() }
            }
        } onCancel: {
            fire()
        }
    }
}

/// Everything that happened, in order.
final class Record: Sendable {
    private let entries = Mutex<[String]>([])

    func add(_ entry: String) { entries.withLock { $0.append(entry) } }

    var all: [String] { entries.withLock { $0 } }
}

/// Time moves only when a test says so.
final class FakeClock: EngineClock {
    private struct Sleeper {
        let deadline: Moment
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let state = Mutex<(now: Moment, sleepers: [Int: Sleeper], last: Int)>((Moment(sinceOrigin: .zero), [:], 0))
    let slept = Signal()

    var now: Moment { state.withLock { $0.now } }

    /// Returns once somebody sleeps until exactly then.
    func isAwaited(at deadline: Moment) async {
        while !Task.isCancelled, !state.withLock({ $0.sleepers.values.contains { $0.deadline == deadline } }) { await Task.yield() }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now + duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for number in due.keys { state.sleepers[number] = nil }
            return due.values.map(\.continuation)
        }
        for continuation in due { continuation.resume(returning: true) }
    }

    func sleep(until deadline: Moment) async throws {
        let number = state.withLock { state in
            state.last += 1
            return state.last
        }
        let isOver = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let answer: Bool? = state.withLock { state in
                    if Task.isCancelled { return false }
                    if state.now >= deadline { return true }
                    state.sleepers[number] = Sleeper(deadline: deadline, continuation: continuation)
                    return nil
                }
                if let answer { continuation.resume(returning: answer) } else { slept.fire() }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: number) }?.continuation.resume(returning: false)
        }
        if !isOver { throw CancellationError() }
    }
}

final class FakeReleasingHands: ReleasingHands {
    let record = Record()
    let letGoOfOne = Signal()
    private let state = Mutex<(personHolds: Set<HeldInput>, starts: [Int32: ProcessStart])>(([], [:]))

    func person(holds input: Set<HeldInput>) { state.withLock { $0.personHolds = input } }
    func started(_ pid: Int32, at start: ProcessStart?) { state.withLock { $0.starts[pid] = start } }

    func personHolds(_ input: HeldInput) -> Bool { state.withLock { $0.personHolds.contains(input) } }
    func processStart(_ pid: Int32) -> ProcessStart? { state.withLock { $0.starts[pid] } }

    func letGo(_ input: HeldInput, in sink: InputSink, tag: Int64) {
        record.add("up \(input.name)\(sink == .session ? "" : " in process") tag \(tag)")
        letGoOfOne.fire()
    }
}

extension HeldInput {
    static let left = HeldInput.button(0)
    static let shift = HeldInput.key(code: 56, flags: 0)

    var name: String {
        switch self {
        case .button(let number): "button \(number)"
        case .key(let code, _): "key \(code)"
        }
    }
}
