import SeatCore
import Testing
@testable import SeatEngine

/// A driver that keeps something about a leased window may drop it when it hears `vacated`.
@Suite struct VacatedTests {
    enum Way: CaseIterable { case otherLease, seatClosed, windowClosed, denied }

    private static func vacated(_ events: AsyncStream<CursorUpdate>, _ h: Harness) async throws -> [CursorEvent] {
        try await within {
            let end = await h.host.snapshot().position
            var found: [CursorEvent] = []
            for await update in events {
                if case .vacated = update.event { found.append(update.event) }
                if update.position >= end { break }
            }
            return found
        }
    }

    @Test(arguments: Way.allCases) func everyWayToLoseAWindowIsToldOnce(_ way: Way) async throws {
        let backend = FakeBackend(.accessibility), h = try Harness([backend])
        let events = h.engine.cursorEvents(), window = Fixture.agentWindow
        let seat = try await h.seat()
        #expect(try await h.perform(Fixture.click, seat).outcome == Fixture.verifiedClick)
        #expect(try await Self.vacated(events, h).isEmpty)
        switch way {
        case .otherLease: try await h.lease(Fixture.otherAgentWindow, for: seat)
        case .seatClosed: _ = try await h.close(seat)
        case .windowClosed: try await h.windowClosed(window)
        case .denied: _ = try await within { await h.host.endLeaseIfDenied(Fixture.candidate(window, nil)) }
        }
        if way != .otherLease { _ = try await h.open() }
        #expect(try await Self.vacated(events, h) == [.vacated(seat, window)])
    }

    enum End: CaseIterable { case limitPassed, windowClosed }

    /// The engine stops waiting for the release, but the backend is still at work in the window.
    @Test(arguments: End.allCases) func aReleaseThatStillRunsDelaysTheNews(_ end: End) async throws {
        let gate = Signal(), backend = GestureBackend(releaseGate: gate), h = try Harness([backend])
        let events = h.engine.cursorEvents(), window = Fixture.agentWindow
        let seat = try await h.seat()
        let closing = Task { try await h.close(seat) }
        try await wait(backend.releaseEntered)
        switch end {
        case .limitPassed:
            try await within { await h.clock.waitForSleepers(1) }
            h.clock.advance(by: Fixture.limits.releaseTimeout)
            #expect(try await within { try await closing.value } == .closed(unreleased: [backend.kind]))
        case .windowClosed: try await h.windowClosed(window)
        }
        #expect(try await Self.vacated(events, h).isEmpty)
        #expect(try await within { await h.host.snapshot().leaving } == [window])
        let told = Task { await events.first { if case .vacated = $0.event { true } else { false } }?.event }
        gate.fire()
        #expect(try await within { await told.value } == .vacated(seat, window))
        #expect(try await within { await h.host.snapshot().leaving }.isEmpty)
        if end == .windowClosed { _ = try await within { try await closing.value } }
    }

    @Test func aWindowThatClosesDuringAnActionIsVacatedAfterTheRelease() async throws {
        let gate = Signal(), backend = GestureBackend(releaseGate: gate), h = try Harness([backend])
        let events = h.engine.cursorEvents()
        let seat = try await h.seat()
        let action = h.start(Fixture.click, seat)
        try await wait(backend.started)
        try await h.windowClosed(Fixture.agentWindow)
        try await wait(backend.releaseEntered)
        #expect(try await Self.vacated(events, h).isEmpty)
        gate.fire()
        _ = try await value(action)
        _ = try await h.open()
        #expect(try await Self.vacated(events, h) == [.vacated(seat, Fixture.agentWindow)])
        backend.resume.fire()
    }
}
