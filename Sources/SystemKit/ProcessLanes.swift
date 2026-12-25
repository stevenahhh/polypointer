import Dispatch
import SeatCore
import Synchronization

public enum LaneError: Error, Hashable, Sendable {
    public enum Reason: Hashable, Sendable {
        case deadline, hung, processExited, cancelled
    }

    /// The work never ran, so nothing reached the target.
    case notStarted(Reason)
    /// The work started and was given up on. It may still take effect.
    case abandoned(Reason)
}

/// What a caller wants when an earlier call into the process has not returned.
public enum HungLanePolicy: Hashable, Sendable {
    /// Fail at once with `notStarted(.hung)`.
    case fail
    /// Stay queued until the lane recovers. For `releaseAll`, which must not overtake a call
    /// that may still post input.
    case wait
}

/// One serial lane per target process for accessibility calls and posted events. Lanes share no
/// thread and no queue, so a hung process holds up only its own lane.
///
/// When a call passes its deadline its caller gets `abandoned(.deadline)` and the lane is hung:
/// work queued behind it fails at once with `notStarted(.hung)`, and so does new work, except
/// for callers that chose `HungLanePolicy.wait`. A blocked call cannot be killed, so the lane is
/// usable again at the moment that call returns; its late result is dropped. When the process
/// exits, everything on its lane fails and the next caller for that pid gets a new lane.
public final class ProcessLanes: Sendable {
    private let clock: any EngineClock
    private let queueTarget: DispatchQueue?
    private let lanes = Mutex<[Int32: Lane]>([:])

    public convenience init(clock: any EngineClock) { self.init(clock: clock, queueTarget: nil) }

    /// `queueTarget` lets a test hold back calls that were made but have not begun.
    init(clock: any EngineClock, queueTarget: DispatchQueue?) {
        self.clock = clock
        self.queueTarget = queueTarget
    }

    /// Waits for the lane, first come first served, and holds it while `body` runs. Call
    /// `permit.authorize(texts:)` inside `body`, right before `turn.call`: authorizing before the wait
    /// would let an event be posted long after it was allowed. Never call this from `offer`, and
    /// never from inside another turn of the same process.
    public func withTurn<T>(
        for pid: Int32, until deadline: Moment, whenHung policy: HungLanePolicy = .fail,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (borrowing LaneTurn) async throws -> T
    ) async throws -> T {
        let lane = lanes.withLock { lanes in
            if let lane = lanes[pid] { return lane }
            let lane = Lane(pid: pid, queueTarget: queueTarget)
            lanes[pid] = lane
            return lane
        }
        try await lane.enter(until: deadline, clock: clock, policy: policy)
        defer { lane.leave() }
        return try await body(LaneTurn(lane: lane, clock: clock))
    }

    func processExited(_ pid: Int32) {
        lanes.withLock { $0.removeValue(forKey: pid) }?.exit()
    }
}

/// Exclusive use of one process's lane, valid only inside `withTurn`.
public struct LaneTurn: ~Copyable {
    fileprivate let lane: Lane
    fileprivate let clock: any EngineClock

    /// Runs blocking `work` on the lane's own thread. Cancelling the task does not interrupt work
    /// that started; the deadline bounds it.
    public func call<T: Sendable>(
        until deadline: Moment, isolation: isolated (any Actor)? = #isolation,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        guard !Task.isCancelled else { throw LaneError.notStarted(.cancelled) }
        guard clock.now < deadline else { throw LaneError.notStarted(.deadline) }
        let outcome = OneShot<Result<T, any Error>>()
        let lane = self.lane
        let clock = self.clock
        let id = try lane.register { outcome.settle(.failure($0)) }
        lane.queue.async {
            guard lane.start(id) else { return }
            let result = Result { try work() }
            if lane.finish(id) { outcome.settle(result) }
        }
        let timer = Task.detached {
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            lane.abandonCall(id, .deadline)
        }
        let result = await outcome.wait()
        timer.cancel()
        return try result.get()
    }
}

private final class Lane: Sendable {
    private struct Waiter {
        let id: UInt64
        let policy: HungLanePolicy
        let outcome: OneShot<LaneError?>
    }

    private struct Call {
        let id: UInt64
        var running = false
        let fail: @Sendable (LaneError) -> Void
    }

    private struct State {
        var held = false
        /// An abandoned call is still running on the lane's thread.
        var stuck = false
        var exited = false
        var call: Call?
        var waiters: [Waiter] = []
        var nextID: UInt64 = 0
        /// Resumptions owed to waiting tasks; `update` runs them after it unlocks.
        var resumptions: [@Sendable () -> Void] = []

        mutating func newID() -> UInt64 {
            nextID += 1
            return nextID
        }

        mutating func grantNext() {
            guard !held, !stuck, !waiters.isEmpty else { return }
            held = true
            let next = waiters.removeFirst().outcome
            resumptions.append { next.settle(nil) }
        }

        mutating func failWaiters(_ reason: LaneError.Reason, where matches: (Waiter) -> Bool) {
            for waiter in waiters where matches(waiter) {
                let outcome = waiter.outcome
                resumptions.append { outcome.settle(.notStarted(reason)) }
            }
            waiters.removeAll(where: matches)
        }

        mutating func abandonCall(_ reason: LaneError.Reason) {
            guard let call else { return }
            self.call = nil
            stuck = call.running
            resumptions.append { call.fail(call.running ? .abandoned(reason) : .notStarted(reason)) }
        }
    }

    let queue: DispatchQueue
    private let state = Mutex(State())

    init(pid: Int32, queueTarget: DispatchQueue?) {
        queue = DispatchQueue(label: "polypointer.lane.\(pid)", qos: .userInitiated, target: queueTarget)
    }

    /// Resuming a task takes that task's own lock, and so does cancelling it, which then calls
    /// `dropWaiter`. A task resumed under `state` could therefore deadlock with its cancellation.
    private func update<R: Sendable>(_ body: (inout State) -> R) -> R {
        let (result, resumptions) = state.withLock { state in
            let result = body(&state)
            defer { state.resumptions = [] }
            return (result, state.resumptions)
        }
        for resume in resumptions { resume() }
        return result
    }

    func enter(
        until deadline: Moment, clock: any EngineClock, policy: HungLanePolicy,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        guard !Task.isCancelled else { throw LaneError.notStarted(.cancelled) }
        guard clock.now < deadline else { throw LaneError.notStarted(.deadline) }
        let queued: Waiter? = try state.withLock { state throws(LaneError) in
            if state.exited { throw .notStarted(.processExited) }
            if state.stuck, policy == .fail { throw .notStarted(.hung) }
            if !state.held, !state.stuck {
                state.held = true
                return nil
            }
            let waiter = Waiter(id: state.newID(), policy: policy, outcome: OneShot())
            state.waiters.append(waiter)
            return waiter
        }
        guard let queued else { return }
        let id = queued.id
        let timer = Task.detached { [self] in
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            dropWaiter(id, .deadline)
        }
        let error = await withTaskCancellationHandler {
            await queued.outcome.wait()
        } onCancel: {
            dropWaiter(id, .cancelled)
        }
        timer.cancel()
        if let error { throw error }
    }

    private func dropWaiter(_ id: UInt64, _ reason: LaneError.Reason) {
        update { $0.failWaiters(reason) { $0.id == id } }
    }

    func leave() {
        update { state in
            state.held = false
            state.grantNext()
        }
    }

    func register(fail: @escaping @Sendable (LaneError) -> Void) throws(LaneError) -> UInt64 {
        try state.withLock { state throws(LaneError) in
            if state.exited { throw .notStarted(.processExited) }
            if state.stuck { throw .notStarted(.hung) }
            precondition(state.call == nil, "a lane turn makes one call at a time")
            let id = state.newID()
            state.call = Call(id: id, fail: fail)
            return id
        }
    }

    /// False when the call was given up on before its work began; the work must not run.
    func start(_ id: UInt64) -> Bool {
        state.withLock { state in
            guard state.call?.id == id else { return false }
            state.call?.running = true
            return true
        }
    }

    /// False when the call was abandoned; its return makes the lane usable again.
    func finish(_ id: UInt64) -> Bool {
        update { state in
            if state.call?.id == id {
                state.call = nil
                return true
            }
            state.stuck = false
            state.grantNext()
            return false
        }
    }

    func abandonCall(_ id: UInt64, _ reason: LaneError.Reason) {
        update { state in
            guard state.call?.id == id else { return }
            state.abandonCall(reason)
            if state.stuck { state.failWaiters(.hung) { $0.policy == .fail } }
        }
    }

    func exit() {
        update { state in
            state.exited = true
            state.abandonCall(.processExited)
            state.failWaiters(.processExited) { _ in true }
        }
    }
}
