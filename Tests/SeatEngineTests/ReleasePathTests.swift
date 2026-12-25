import SeatCore
import Testing
@testable import SeatEngine

private let click = Fixture.click
private let pointerDrag = Fixture.pointerDrag

@Suite struct ReleasePath {
    /// The last resort of a process that ends. After a seat closed there is nothing left to release.
    @Test func aReleaseAtOnceEndsEveryPermitAndReachesEveryBackendOfAnOpenSeat() async throws {
        let gesture = GestureBackend(), other = FakeBackend(.accessibility)
        let h = try Harness([gesture, other])
        let closed = try await h.open(), seat = try await h.seat()
        _ = try await h.close(closed)
        let before = other.releases.count
        let action = h.start(click, seat)
        try await wait(gesture.started)
        try await within { await h.host.releaseAtOnce() }
        #expect(other.releases.dropFirst(before) == [seat])
        gesture.resume.fire()
        try await wait(gesture.finished)
        #expect(gesture.lateError == .stopped)
        _ = try await value(action)
    }

    @Test func leaseSwitchAwayFromUnreleasedInputQuarantinesTheWindow() async throws {
        let gate = Signal(), backend = GestureBackend(releaseGate: gate)
        let h = try Harness([backend])
        let events = h.engine.cursorEvents()
        let seat = try await h.seat()
        let other = try await h.open()

        let action = h.start(click, seat)
        try await wait(backend.started)
        h.clock.advance(by: Fixture.limits.actionTimeout)
        try await wait(backend.releaseEntered)
        h.clock.advance(by: Fixture.limits.releaseTimeout)
        let receipt = try await value(action)
        #expect(receipt.unreleased == [.cdp])

        try await h.lease(Fixture.otherAgentWindow, for: seat)
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(Fixture.agentWindow, for: other) }
        let stuck = try await within { await events.first { if case .inputStuck = $0.event { true } else { false } }?.event }
        #expect(stuck == .inputStuck(Fixture.agentWindow, unreleased: [.cdp]))
        try await h.windowClosed(Fixture.agentWindow)
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(Fixture.agentWindow, for: other) }
        gate.fire()
        #expect(try await h.vacated(events) == .vacated(seat, Fixture.agentWindow))
        try await h.lease(Fixture.agentWindow, for: other)
    }

    /// As `InputBackend.releaseAll` promises, also when the last resort finds a release that hangs.
    @Test func aReleaseAtOnceJoinsTheReleaseThatRuns() async throws {
        let gate = Signal(), backend = GestureBackend(releaseGate: gate)
        let h = try Harness([backend])
        let seat = try await h.seat()
        let closing = Task { try await h.close(seat) }
        try await wait(backend.releaseEntered)
        let atOnce = Task { await h.host.releaseAtOnce() }
        try await within { while await h.engine.stopEpoch.current == 0 { await Task.yield() } }
        for _ in 0..<1000 { await Task.yield() }
        #expect(backend.releaseCalls == 1)
        gate.fire()
        try await within { await atOnce.value }
        _ = try await closing.value
    }

    @Test func aBackendReleasesASeatOnceAtATime() async throws {
        let gate = Signal(), backend = GestureBackend(releaseGate: gate), releases = InputReleases()
        let seat = try await Harness([backend]).open()
        let first = releases.release(seat, by: backend), second = releases.release(seat, by: backend)
        gate.fire()
        try await within { for task in [first, second] { await task.value } }
        #expect(backend.releaseCalls == 1)
        try await within { await releases.release(seat, by: backend).value }
        #expect(backend.releaseCalls == 2)
    }

    /// Runs a click whose backend hangs in `perform` and then in `releaseAll`, past both bounds.
    private func hangRelease(of backend: GestureBackend, _ h: Harness, _ seat: SeatID) async throws {
        let action = h.start(click, seat)
        try await wait(backend.started)
        h.clock.advance(by: Fixture.limits.actionTimeout)
        try await wait(backend.releaseEntered)
        try await within { await h.clock.waitForSleepers(1) }
        h.clock.advance(by: Fixture.limits.releaseTimeout)
        #expect(try await value(action).unreleased == [.cdp])
    }

    @Test func hungReleaseDoesNotBlockALaterActionsReleaseOnAnotherBackend() async throws {
        let hung = GestureBackend(.cdp, releaseGate: Signal())
        let other = FakeBackend(.pointerTakeover, script: FakeBackend.failingAfterDispatch(.deadline))
        let h = try Harness([hung, other])
        let seat = try await h.seat()
        try await hangRelease(of: hung, h, seat)

        let receipt = try await h.perform(pointerDrag, seat)
        #expect(receipt.outcome == .uncertain(Observation("permit deadline passed during dispatch")))
        #expect(receipt.unreleased.isEmpty)
        #expect(other.releases == [seat])
    }

    @Test func hungReleaseDoesNotBlockCloseFromReleasingOtherBackends() async throws {
        let gate = Signal()
        let hung = GestureBackend(.cdp, releaseGate: gate)
        let other = FakeBackend(.accessibility)
        let h = try Harness([hung, other])
        let seat = try await h.seat()
        try await hangRelease(of: hung, h, seat)

        let closing = Task { try await h.close(seat) }
        try await wait(other.released)
        #expect(hung.releases.isEmpty)
        #expect(hung.releaseCalls == 1)
        gate.fire()
        #expect(try await within { try await closing.value } == .closed(unreleased: []))
        try await h.lease(Fixture.agentWindow, for: try await h.open())
    }

    @Test func backendStillReleasingGetsNoNewActionFromTheSeat() async throws {
        let hung = GestureBackend(.cdp, releaseGate: Signal())
        let h = try Harness([hung])
        let seat = try await h.seat()
        try await hangRelease(of: hung, h, seat)

        #expect(try await h.perform(click, seat).outcome == .refused(.busy))
        #expect(hung.events == ["down"])
    }

    @Test func lateReleaseLiftsTheQuarantineOfAWindowThatLeftTheSeat() async throws {
        let gate = Signal()
        let hung = GestureBackend(.cdp, releaseGate: gate)
        let h = try Harness([hung])
        let events = h.engine.cursorEvents()
        let seat = try await h.seat()
        try await hangRelease(of: hung, h, seat)
        try await h.lease(Fixture.otherAgentWindow, for: seat)

        let other = try await h.open()
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(Fixture.agentWindow, for: other) }
        gate.fire()
        #expect(try await h.vacated(events) == .vacated(seat, Fixture.agentWindow))
        try await h.lease(Fixture.agentWindow, for: other)
    }

    /// The agent only leases the other windows. A backend that still releases gets no action in them.
    @Test func aReleaseThatHangsKeepsOnlyItsOwnWindow() async throws {
        let gate = Signal(), hung = GestureBackend(.cdp, releaseGate: gate), h = try Harness([hung])
        defer { gate.fire() }
        let events = h.engine.cursorEvents(), seat = try await h.seat()
        try await hangRelease(of: hung, h, seat)
        let others = (20..<50).map { WindowRef(pid: 200, windowID: $0) }
        for window in others { try await h.lease(window, for: seat) }
        let closing = Task { try await h.close(seat) }
        try await within { await h.clock.waitForSleepers(1) }
        h.clock.advance(by: Fixture.limits.releaseTimeout)
        #expect(try await within { try await closing.value } == .closed(unreleased: [.cdp]))

        let now = try await within { await h.host.snapshot() }
        #expect(now.leaving == [Fixture.agentWindow] && now.stuckInput == [Fixture.agentWindow: [.cdp]])
        let next = try await h.open()
        for window in others { try await h.lease(window, for: next) }
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(Fixture.agentWindow, for: next) }
        let end = try await within { await h.host.snapshot().position }
        let told = try await within {
            var told: [WindowRef] = []
            for await update in events {
                if case .inputStuck(let window, _) = update.event { told.append(window) }
                if update.position >= end { break }
            }
            return told
        }
        #expect(told == [Fixture.agentWindow])
    }

    @Test func releasesOfOneBackendForOneSeatNeverOverlap() async throws {
        let held = GestureBackend(.cdp, releaseGate: Signal())
        let h = try Harness([held])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(held.started)
        try await h.stop()
        try await wait(held.releaseEntered)
        let closing = Task { try await h.close(seat) }
        try await within { await h.clock.waitForSleepers(2) }
        h.clock.advance(by: Fixture.limits.releaseTimeout)

        #expect(try await within { try await closing.value } == .closed(unreleased: [.cdp]))
        #expect(held.releaseCalls == 1)
        let receipt = try await value(action)
        #expect(receipt.outcome == .stopped(.humanStop, eventsPosted: 1))
        #expect(receipt.unreleased == [.cdp])
    }

    @Test func interruptionSealsThePermitBeforeTheReleaseFinishes() async throws {
        let gate = Signal()
        let backend = GestureBackend(releaseGate: gate)
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        try await h.windowClosed(Fixture.agentWindow)
        try await wait(backend.releaseEntered)
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .deadline)
        gate.fire()
        #expect(try await value(action).outcome == .stopped(.windowClosed, eventsPosted: 1))
    }
}
