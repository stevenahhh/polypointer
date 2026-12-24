import SeatCore
import Testing
@testable import SeatEngine

private let click = Fixture.click

@Suite struct Seats {
    @Test func atMostFourSeats() async throws {
        let h = try Harness([])
        var seats: [SeatID] = []
        for _ in 0..<4 { seats.append(try await h.open()) }
        await #expect(throws: SeatError.limitReached) { try await h.open() }

        _ = try await h.close(seats[1])
        let reopened = try await h.open()
        #expect(reopened.slot == seats[1].slot)
        #expect(reopened != seats[1])
    }

    @Test func busySeatRefusesASecondAction() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let first = h.start(click, seat)
        try await wait(backend.started)
        #expect(try await h.perform(click, seat).outcome == .refused(.busy))

        backend.resume.fire()
        #expect(try await value(first).outcome == .done(Observation("drop observed")))
    }

    @Test func closeTwiceReleasesOnce() async throws {
        let backends = [FakeBackend(.cdp), FakeBackend(.accessibility)]
        let h = try Harness(backends)
        let seat = try await h.seat()

        #expect(try await h.close(seat) == .closed(unreleased: []))
        #expect(try await h.close(seat) == .alreadyClosed)
        for backend in backends { #expect(backend.releases == [seat]) }
    }

    @Test func cancelledCloseStillReleases() async throws {
        let backend = FakeBackend(.accessibility)
        let h = try Harness([backend])
        let seat = try await h.seat()
        let go = Signal()
        let close = Task {
            await go.wait()
            return await h.engine.closeSeat(seat)
        }
        close.cancel()
        go.fire()
        #expect(try await within { await close.value } == .closed(unreleased: []))
        #expect(backend.releases == [seat])
        try await h.lease(Fixture.agentWindow, for: try await h.open())
    }

    @Test func closeKeepsTheLeaseUntilReleaseFinishes() async throws {
        let gate = Signal()
        let backend = GestureBackend(releaseGate: gate)
        let h = try Harness([backend])
        let seat = try await h.seat()
        let other = try await h.open()

        let closing = Task { try await h.close(seat) }
        try await wait(backend.releaseEntered)
        await #expect(throws: LeaseError.heldByAnotherSeat) { try await h.lease(Fixture.agentWindow, for: other) }
        gate.fire()
        #expect(try await within { try await closing.value } == .closed(unreleased: []))
        try await h.lease(Fixture.agentWindow, for: other)
    }

    @Test func unreleasedInputQuarantinesTheWindowUntilItsReleaseReturns() async throws {
        let gate = Signal(), backend = GestureBackend(releaseGate: gate)
        let h = try Harness([backend])
        let events = h.engine.cursorEvents()
        let seat = try await h.seat()
        let other = try await h.open()

        let closing = Task { try await h.close(seat) }
        try await wait(backend.releaseEntered)
        h.clock.advance(by: Fixture.limits.releaseTimeout)
        #expect(try await within { try await closing.value } == .closed(unreleased: [.cdp]))
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(Fixture.agentWindow, for: other) }
        let stuck = try await within { await events.first { if case .inputStuck = $0.event { true } else { false } }?.event }
        #expect(stuck == .inputStuck(Fixture.agentWindow, unreleased: [.cdp]))

        try await h.windowClosed(Fixture.agentWindow)
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(Fixture.agentWindow, for: other) }
        gate.fire()
        #expect(try await h.vacated(events) == .vacated(seat, Fixture.agentWindow))
        try await h.lease(Fixture.agentWindow, for: other)
    }
}
