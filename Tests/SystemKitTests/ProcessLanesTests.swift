@_spi(PermitMint) import SeatCore
import Dispatch
import Synchronization
import Testing
@testable import SystemKit

struct ProcessLanesTests {
    let clock = FakeClock()
    let lanes: ProcessLanes

    init() { lanes = ProcessLanes(clock: clock) }

    private func start<T: Sendable>(
        _ pid: Int32, enter: Duration = .seconds(100), call: Duration = .seconds(100),
        whenHung: HungLanePolicy = .fail, _ work: @escaping @Sendable () -> T
    ) -> Task<T, any Error> {
        let enterBy = clock.now + enter, returnBy = clock.now + call
        return Task { [lanes] in
            try await lanes.withTurn(for: pid, until: enterBy, whenHung: whenHung) { turn in
                try await turn.call(until: returnBy) { work() }
            }
        }
    }

    @Test func hungProcessTimesOutWithoutBlockingAnotherLane() async throws {
        let blocker = Blocker()
        defer { blocker.open() }
        let hung = start(1, call: .seconds(1)) { blocker.block() }
        try await blocker.entered()

        #expect(try await value(start(2) { "answered" }) == "answered")

        try await clock.waitForSleepers(1)
        clock.advance(by: .seconds(1))
        #expect(try await laneError(hung) == .abandoned(.deadline))
        #expect(try await value(start(2) { "still" }) == "still")
    }

    @Test func workBehindAHungCallFailsAndTheLaneRecoversWhenTheCallReturns() async throws {
        let blocker = Blocker()
        let ran = Mutex<[String]>([])
        let hung = start(1, call: .seconds(1)) { blocker.block() }
        try await blocker.entered()
        let queued = start(1) { ran.withLock { $0.append("queued") } }
        try await clock.waitForSleepers(2)
        let patient = start(1, whenHung: .wait) { ran.withLock { $0.append("patient") } }
        try await clock.waitForSleepers(3)

        clock.advance(by: .seconds(1))
        #expect(try await laneError(hung) == .abandoned(.deadline))
        #expect(try await laneError(queued) == .notStarted(.hung))
        #expect(try await laneError(start(1) { ran.withLock { $0.append("new") } }) == .notStarted(.hung))
        #expect(ran.withLock { $0 } == [])

        blocker.open()
        #expect(try await laneError(patient) == nil)
        #expect(try await laneError(start(1) { ran.withLock { $0.append("after") } }) == nil)
        #expect(ran.withLock { $0 } == ["patient", "after"])
    }

    @Test func holderCannotCallAgainAfterItsCallWasAbandoned() async throws {
        let blocker = Blocker()
        defer { blocker.open() }
        let clock = self.clock
        let second = Task { [lanes] in
            try await lanes.withTurn(for: 1, until: clock.now + .seconds(100)) { turn in
                try? await turn.call(until: clock.now + .seconds(1)) { blocker.block() }
                try await turn.call(until: clock.now + .seconds(100)) {}
            }
        }
        try await blocker.entered()
        try await clock.waitForSleepers(1)
        clock.advance(by: .seconds(1))
        #expect(try await laneError(second) == .notStarted(.hung))
    }

    @Test func oneLaneRunsTurnsOneAtATimeInOrder() async throws {
        let blocker = Blocker()
        let order = Mutex<[Int]>([])
        var turns = [start(1) { blocker.block() }]
        try await blocker.entered()
        for number in 1...3 {
            turns.append(start(1) { order.withLock { $0.append(number) } })
            try await clock.waitForSleepers(number + 1)
        }
        #expect(order.withLock { $0 } == [])
        blocker.open()
        for turn in turns { #expect(try await laneError(turn) == nil) }
        #expect(order.withLock { $0 } == [1, 2, 3])
    }

    @Test func waitingTurnGivesUpAtItsDeadlineOrWhenCancelled() async throws {
        let blocker = Blocker()
        let ran = Mutex(0)
        let busy = start(1) { blocker.block() }
        try await blocker.entered()
        let late = start(1, enter: .seconds(1)) { ran.withLock { $0 += 1 } }
        try await clock.waitForSleepers(2)
        let cancelled = start(1) { ran.withLock { $0 += 1 } }
        try await clock.waitForSleepers(3)

        cancelled.cancel()
        #expect(try await laneError(cancelled) == .notStarted(.cancelled))
        clock.advance(by: .seconds(1))
        #expect(try await laneError(late) == .notStarted(.deadline))

        blocker.open()
        #expect(try await laneError(busy) == nil)
        #expect(try await laneError(start(1) {}) == nil)
        #expect(ran.withLock { $0 } == 0)
        #expect(clock.sleeperCount == 0)
    }

    @Test func processExitDuringACallFailsItsLaneAndLeavesANewOneUsable() async throws {
        let blocker = Blocker()
        let ran = Mutex(0)
        let running = start(1) { blocker.block() }
        try await blocker.entered()
        let queued = start(1, whenHung: .wait) { ran.withLock { $0 += 1 } }
        try await clock.waitForSleepers(2)

        lanes.processExited(1)
        #expect(try await laneError(running) == .abandoned(.processExited))
        #expect(try await laneError(queued) == .notStarted(.processExited))
        #expect(try await value(start(1) { "new process" }) == "new process")

        blocker.open()
        #expect(try await laneError(start(1) {}) == nil)
        #expect(ran.withLock { $0 } == 0)
    }

    @Test func callGivenUpBeforeItBeganNeverRuns() async throws {
        let held = DispatchQueue(label: "held")
        held.suspend()
        let lanes = ProcessLanes(clock: clock, queueTarget: held)
        let clock = self.clock
        let ran = Mutex<[String]>([])
        let late = Task {
            try await lanes.withTurn(for: 1, until: clock.now + .seconds(100)) { turn in
                try await turn.call(until: clock.now + .seconds(1)) { ran.withLock { $0.append("late") } }
            }
        }
        do {
            defer { held.resume() }
            try await clock.waitForSleeper(in: .seconds(1))
            clock.advance(by: .seconds(1))
            #expect(try await laneError(late) == .notStarted(.deadline))
        }
        let next = Task {
            try await lanes.withTurn(for: 1, until: clock.now + .seconds(100)) { turn in
                try await turn.call(until: clock.now + .seconds(100)) { ran.withLock { $0.append("next") } }
            }
        }
        #expect(try await laneError(next) == nil)
        #expect(ran.withLock { $0 } == ["next"])
    }

    /// A lane that resumed a waiter under its own lock would deadlock with the waiter's cancellation.
    @Test func cancellingAWaiterWhileItGetsTheLaneNeverBlocksTheLane() async throws {
        for _ in 0..<2000 {
            let waiter = try await within { [self] in
                try await lanes.withTurn(for: 1, until: clock.now + .seconds(100)) { _ in
                    let waiter = start(1) {}
                    try await clock.waitForSleepers(1)
                    Task.detached { waiter.cancel() }
                    return waiter
                }
            }
            #expect(try await [nil, .notStarted(.cancelled)].contains(laneError(waiter)))
        }
    }

    /// The use the lanes are made for: a driver holds its borrowed permit across the turn and
    /// authorizes only once it owns the lane.
    @Test func driverAuthorizesInsideItsTurnAndPostsNothingAfterAStop() async throws {
        let validity = StoppableValidity()
        let blocker = Blocker()
        let busy = start(1) { blocker.block() }
        try await blocker.entered()
        let posted = Mutex(0)
        let clock = self.clock
        let action = Task { [lanes] in
            let permit = ActionPermit(
                seat: SeatID(slot: 0, serial: 1), window: WindowRef(pid: 1, windowID: 1), guardPlan: .verifyOnly,
                epoch: 0, deadline: clock.now + .seconds(100), textsMustBeUnchanged: false, validity: validity
            )
            try await Self.post(permit, lanes) { posted.withLock { $0 += 1 } }
        }
        try await clock.waitForSleepers(2)
        validity.stop()
        blocker.open()
        #expect(try await laneError(busy) == nil)
        await #expect(throws: ActionError.stopped) { try await within { try await action.value } }
        #expect(posted.withLock { $0 } == 0)
    }

    private static func post(
        _ permit: borrowing ActionPermit, _ lanes: ProcessLanes, _ event: @escaping @Sendable () -> Void
    ) async throws {
        let deadline = permit.deadline
        try await lanes.withTurn(for: permit.window.pid, until: deadline) { turn in
            try permit.authorize(texts: .compared)
            try await turn.call(until: deadline, event)
        }
    }
}

private final class StoppableValidity: PermitValidity {
    let stopSignal = StopSignal()
    private let epoch = Mutex<UInt64>(0)

    var currentEpoch: UInt64 { epoch.withLock { $0 } }

    func authorizeEvent(deadline: Moment, unless refusal: ActionError?) throws(ActionError) {}

    func stop() { epoch.withLock { $0 += 1 } }
}
