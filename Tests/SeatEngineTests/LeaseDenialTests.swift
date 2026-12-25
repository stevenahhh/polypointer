import SeatCore
import Testing
@testable import SeatEngine

private let click = Fixture.click
private let window = Fixture.agentWindow

/// A leased window whose app may no longer be leased.
@Suite struct LeaseDenial {
    private static let denied = "com.apple.keychainaccess"

    private func deny(_ h: Harness, _ bundle: String? = LeaseDenial.denied) async throws -> Bool {
        try await within { await h.host.endLeaseIfDenied(Fixture.candidate(window, bundle)) }
    }

    @Test(arguments: [LeaseDenial.denied, nil] as [String?])
    func idleLeaseEndsAndEveryBackendReleases(_ bundle: String?) async throws {
        let backends = [FakeBackend(.cdp), FakeBackend(.accessibility)]
        let h = try Harness(backends)
        let seat = try await h.seat()

        #expect(try await deny(h, bundle))
        #expect(try await h.leased(seat) == nil)
        for backend in backends { #expect(backend.releases == [seat]) }
        #expect(try await h.perform(click, seat).outcome == .refused(.leaseLost))
        #expect(try await !deny(h, bundle), "there is no lease left to end")

        try await h.lease(Fixture.otherAgentWindow, for: seat)
        #expect(try await h.perform(click, seat).backend == .cdp)
    }

    @Test func allowedAppKeepsItsLease() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()
        let action = h.start(click, seat)
        try await wait(backend.started)

        #expect(try await !deny(h, "com.example.renamed"))
        backend.resume.fire()
        #expect(try await value(action).outcome == .done(Observation("drop observed")))
        #expect(try await h.leased(seat) == window)
    }

    @Test func actionEndsBeforeItsNextEventAndNamesTheCause() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()
        let action = h.start(click, seat)
        try await wait(backend.started)

        #expect(try await deny(h))
        let receipt = try await value(action)
        #expect(receipt.outcome == .stopped(.leaseDenied, eventsPosted: 1))
        #expect(receipt.unreleased.isEmpty)
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
        #expect(!backend.releases.isEmpty)
        #expect(try await h.leased(seat) == nil)
    }

    @Test func nothingIsDispatchedWhenTheLeaseEndsDuringAPrompt() async throws {
        let backend = FakeBackend(.accessibility)
        let gate = SilentGate()
        let h = try Harness([backend], classifier: FixedRisk(level: .risky), gate: gate)
        let seat = try await h.seat()
        let action = h.start(click, seat)
        try await wait(gate.entered)

        #expect(try await deny(h))
        #expect(try await value(action).outcome == .stopped(.leaseDenied, eventsPosted: 0))
        #expect(backend.performCount == 0)
    }

    /// Denied while its input is still being released: the seat keeps the window and does nothing else.
    @Test func seatWaitsUntilTheReleaseIsOver() async throws {
        let gate = Signal()
        let backend = GestureBackend(releaseGate: gate)
        let h = try Harness([backend])
        let seat = try await h.seat(), other = try await h.open()
        let ending = Task { try await deny(h) }
        try await wait(backend.releaseEntered)

        #expect(try await h.perform(click, seat).outcome == .refused(.leaseLost))
        await #expect(throws: LeaseError.seatBusy) { try await h.lease(Fixture.otherAgentWindow, for: seat) }
        await #expect(throws: LeaseError.heldByAnotherSeat) { try await h.lease(window, for: other) }
        #expect(try await !deny(h), "it is ending already")
        gate.fire()
        #expect(try await within { try await ending.value })
        #expect(backend.events.isEmpty)
        try await h.lease(Fixture.otherAgentWindow, for: seat)
    }

    @Test(arguments: [false, true])
    func inputThatIsNotReleasedQuarantinesTheWindow(whileActing: Bool) async throws {
        let gate = Signal(), backend = GestureBackend(releaseGate: gate)
        let h = try Harness([backend])
        let events = h.engine.cursorEvents()
        let seat = try await h.seat(), other = try await h.open()
        let action = whileActing ? h.start(click, seat) : nil
        if whileActing { try await wait(backend.started) }

        let ending = Task { try await deny(h) }
        try await wait(backend.releaseEntered)
        for _ in 0..<(whileActing ? 2 : 1) {
            try await within { await h.clock.waitForSleepers(1) }
            h.clock.advance(by: Fixture.limits.releaseTimeout)
        }
        #expect(try await within { try await ending.value })
        if let action {
            let receipt = try await value(action)
            #expect(receipt.outcome == .stopped(.leaseDenied, eventsPosted: 1))
            #expect(receipt.unreleased == [.cdp])
        }
        #expect(backend.releaseCalls == 1)
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(window, for: other) }
        let stuck = try await within { await events.first { if case .inputStuck = $0.event { true } else { false } }?.event }
        #expect(stuck == .inputStuck(window, unreleased: [.cdp]))
        try await h.windowClosed(window)
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(window, for: other) }
        gate.fire()
        #expect(try await h.vacated(events) == .vacated(seat, window))
        try await h.lease(window, for: other)
    }

    /// The seat closes during the release of the denied lease, and its own release never ends.
    @Test func seatThatClosesMeanwhileStillQuarantinesTheWindow() async throws {
        let gate = Signal()
        let first = GestureBackend(.cdp, releaseGate: gate)
        let h = try Harness([first])
        let seat = try await h.seat(), other = try await h.open()
        let ending = Task { try await deny(h) }
        try await wait(first.releaseEntered)
        let closing = Task { try await h.close(seat) }
        try await within { await h.clock.waitForSleepers(2) }

        h.clock.advance(by: Fixture.limits.releaseTimeout)
        #expect(try await within { try await closing.value } == .closed(unreleased: [.cdp]))
        #expect(try await within { try await ending.value })
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(window, for: other) }
    }

    /// The seat closes half a release period after the denial, so only the denial gives up waiting.
    @Test func closingSeatKeepsTheWindowUntilItsOwnReleaseIsOver() async throws {
        let gate = Signal()
        let backend = GestureBackend(releaseGate: gate)
        let h = try Harness([backend])
        let seat = try await h.seat(), other = try await h.open()
        let ending = Task { try await deny(h) }
        try await wait(backend.releaseEntered)
        try await within { await h.clock.waitForSleepers(1) }
        h.clock.advance(by: Fixture.limits.releaseTimeout / 2)
        let closing = Task { try await h.close(seat) }
        try await within { await h.clock.waitForSleepers(2) }
        h.clock.advance(by: Fixture.limits.releaseTimeout / 2)
        #expect(try await within { try await ending.value })
        await #expect(throws: LeaseError.heldByAnotherSeat) { try await h.lease(window, for: other) }

        gate.fire()
        #expect(try await within { try await closing.value } == .closed(unreleased: []))
        try await h.lease(window, for: other)
    }

    /// The next holder has another window with the same number.
    @Test func windowThatClosesMeanwhileIsNotTakenFromItsNextHolder() async throws {
        let gate = Signal()
        let backend = GestureBackend(releaseGate: gate)
        let h = try Harness([backend])
        let seat = try await h.seat(identity: 1), other = try await h.open()
        let ending = Task { try await deny(h) }
        try await wait(backend.releaseEntered)
        try await h.windowClosed(window)
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(window, identity: 1, for: other) }
        try await h.lease(window, identity: 2, for: other)

        gate.fire()
        _ = try await within { try await ending.value }
        #expect(try await h.leased(other) == window)
        #expect(try await h.leased(seat) == nil)
    }
}
