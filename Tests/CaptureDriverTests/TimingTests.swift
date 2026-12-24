import Dispatch
import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Testing
@testable import CaptureDriver

struct TimingTests {
    @Test(arguments: [Step.leaseQuestion(1), .listing, .leaseQuestion(2), .imaging, .leaseQuestion(3), .leaseQuestion(4)])
    func aHungStepEndsAtTheDeadlineAndBlocksNoOtherWindow(step: Step) async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(step)
        defer { release.fire() }
        let hung = rig.start()
        try await within { await entered.wait() }

        rig.desk.set { $0.hooks = [:] }
        _ = try await rig.result(Desk.neighbor).get()

        rig.clock.advance(by: timeout)
        #expect(try await within { await hung.value }.error == .deadline)
    }

    /// In each step, as many calls block as Swift's pool has threads. If they ran there, nothing
    /// else could, not even the limit of `within`, so the way out runs on a queue of its own.
    /// Serialized, because Dispatch has a limit of blocked threads too.
    @Test(.serialized, arguments: [Step.lookup(1), .permission(1), .listing, .filter, .imaging, .encoding])
    func blockedCallsDoNotHoldBackTheDeadline(kind: Step) async throws {
        let rig = Rig()
        let count = ProcessInfo.processInfo.activeProcessorCount
        let windows = (1...count).map { WindowRef(pid: Desk.window.pid, windowID: UInt32(100 + $0)) }
        rig.desk.set { state in
            for window in windows { state.facts[window] = state.facts[Desk.window] }
            state.listed = windows
        }
        let allEntered = Signal()
        let gate = DispatchSemaphore(value: 0)
        let starved = Signal()
        let wayOut = DispatchWorkItem { [starved] in
            starved.fire()
            for _ in windows { gate.signal() }
        }
        DispatchQueue(label: "way out").asyncAfter(deadline: .now() + 10, execute: wayOut)
        defer {
            wayOut.cancel()
            for _ in windows { gate.signal() }
        }
        let steps: [Step] = switch kind {
        case .lookup: (1...count).map { .lookup($0) }
        case .permission: (1...count).map { .permission($0) }
        default: [kind]
        }
        let arrivals = Arrivals(count, allEntered)
        for step in steps {
            rig.desk.during(step) {
                arrivals.arrive()
                gate.wait()
            }
        }
        // Each window has a capture object of its own, so that no limit is below the number of cores.
        let hung = windows.map { Rig(rig.desk, clock: rig.clock).start($0) }
        try await within { await allEntered.wait() }
        rig.clock.advance(by: timeout)
        for capture in hung { #expect(try await within { await capture.value }.error == .deadline) }
        #expect(!starved.hasFired)
    }

    @Test func aResultReadyAtTheDeadlineIsDroppedEvenWhenTheTimerIsLate() async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(.leaseQuestion(1))
        let task = rig.start()
        try await within { await entered.wait() }
        try await rig.clock.waitForSleeper()
        rig.desk.during(.leaseQuestion(4)) { [clock = rig.clock] in clock.advance(by: timeout, wakingSleepers: false) }
        release.fire()
        #expect(try await within { await task.value }.error == .deadline)
    }

    /// The answers are still fresh, so only the deadline speaks against the return.
    @Test func theDeadlineCanPassOnTheWayToTheCaller() async throws {
        let rig = Rig()
        let step = WindowCapture.maxAnswerAge / 2
        rig.desk.during(.encoding) { [clock = rig.clock] in clock.advance(by: timeout - step, wakingSleepers: false) }
        rig.desk.during(.leaseQuestion(4)) { [clock = rig.clock] in
            clock.duringRead(1) { clock.advance(by: step, wakingSleepers: false) }
        }
        #expect(try await rig.error() == .deadline)
    }

    @Test func aListThatArrivesBeforeALateTimerStartsNoCapture() async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(.leaseQuestion(1))
        let task = rig.start()
        try await within { await entered.wait() }
        try await rig.clock.waitForSleeper()
        rig.desk.during(.listing) { [clock = rig.clock] in clock.advance(by: timeout, wakingSleepers: false) }
        release.fire()
        #expect(try await within { await task.value }.error == .deadline)
        #expect(rig.desk.get(\.captured).isEmpty)
    }

    @Test func aListThatArrivesLateStartsNoCapture() async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(.listing)
        let ended = Signal()
        let hung = rig.start(ended: ended)
        try await within { await entered.wait() }
        rig.clock.advance(by: timeout)
        #expect(try await within { await hung.value }.error == .deadline)
        release.fire()
        try await within { await ended.wait() }
        #expect(rig.desk.get(\.captured).isEmpty)
    }

    @Test(arguments: [Step.listing, .imaging, .leaseQuestion(3), .leaseQuestion(4)])
    func cancellingEndsAHungCaptureAtOnce(step: Step) async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(step)
        defer { release.fire() }
        let hung = rig.start()
        try await within { await entered.wait() }
        hung.cancel()
        #expect(try await within { await hung.value }.error == .cancelled)
    }

    /// The time is read once by the last check and once more right before the return.
    @Test func aCancellationAfterTheLastAnswerStillCounts() async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(.leaseQuestion(1))
        let task = rig.start()
        try await within { await entered.wait() }
        rig.desk.during(.leaseQuestion(4)) { [clock = rig.clock] in clock.duringRead(2) { task.cancel() } }
        release.fire()
        #expect(try await within { await task.value }.error == .cancelled)
    }

    @Test func workGivenUpOnDuringALeaseQuestionGoesNoFurther() async throws {
        let rig = Rig()
        let (entered, release) = rig.desk.hang(.leaseQuestion(2))
        let ended = Signal()
        let task = rig.start(ended: ended)
        try await within { await entered.wait() }
        task.cancel()
        #expect(try await within { await task.value }.error == .cancelled)
        release.fire()
        try await within { await ended.wait() }
        #expect(rig.desk.get(\.steps).last == .leaseQuestion(2))
    }

    @Test(arguments: [1, 2])
    func workGivenUpOnDuringAPermissionCheckGoesNoFurther(number: Int) async throws {
        let rig = Rig()
        let (entered, ended) = (Signal(), Signal())
        let gate = DispatchSemaphore(value: 0)
        rig.desk.during(.permission(number)) {
            entered.fire()
            gate.wait()
        }
        let task = rig.start(ended: ended)
        try await within { await entered.wait() }
        task.cancel()
        let error = try? await within { await task.value }.error
        gate.signal()
        #expect(error == .cancelled)
        try await within { await ended.wait() }
        #expect(rig.desk.get(\.steps).last == .permission(number))
    }
}
