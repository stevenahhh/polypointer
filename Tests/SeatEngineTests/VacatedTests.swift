import SeatCore
import Synchronization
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

    /// The second one is another window with the same number.
    @Test func aWindowThatLeavesTwiceIsLeavingUntilBothReleasesReturn() async throws {
        let backend = SeatwiseBackend(), h = try Harness([backend]), window = Fixture.agentWindow
        let first = try await h.seat(identity: 1), second = try await h.open()
        defer { for seat in [first, second] { backend[seat].goOn.fire() } }
        for seat in [first, second] {
            if seat == second { try await h.lease(window, identity: 2, for: seat) }
            let closing = Task { try await h.close(seat) }
            try await wait(backend[seat].entered)
            h.clock.advance(by: Fixture.limits.releaseTimeout)
            #expect(try await within { try await closing.value } == .closed(unreleased: [backend.kind]))
            if seat == first { try await h.windowClosed(window) }
        }

        let events = h.engine.cursorEvents()
        for seat in [first, second] {
            backend[seat].goOn.fire()
            #expect(try await h.vacated(events) == .vacated(seat, window))
            #expect(try await within { await h.host.snapshot().leaving } == (seat == first ? [window] : []))
        }
    }

    /// The window closes under an action, before anybody knows that its release hangs. The app keeps the window.
    @Test(arguments: [true, false]) func aClosedWindowIsShownAndRefusedUntilItsReleaseReturns(toSameAgent: Bool) async throws {
        let gate = Signal(), backend = GestureBackend(releaseGate: gate), h = try Harness([backend]), window = Fixture.agentWindow
        defer {
            gate.fire()
            backend.resume.fire()
        }
        let events = h.engine.cursorEvents(), seat = try await h.seat(identity: 1)
        let action = h.start(Fixture.click, seat)
        try await wait(backend.started)
        try await h.windowClosed(window)
        try await wait(backend.releaseEntered)
        h.clock.advance(by: Fixture.limits.releaseTimeout)
        _ = try await value(action)
        #expect(try await within { await h.host.snapshot().stuckInput } == [window: [backend.kind]])
        let told = try await within { await events.first { if case .inputStuck = $0.event { true } else { false } }?.event }
        #expect(told == .inputStuck(window, unreleased: [backend.kind]))

        let next = toSameAgent ? seat : try await h.open()
        for identity in [1, nil] as [UInt64?] {
            await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(window, identity: identity, for: next) }
        }
        gate.fire()
        #expect(try await h.vacated(events) == .vacated(seat, window))
        #expect(try await within { await h.host.snapshot().stuckInput } == [:])
        try await h.lease(window, identity: 1, for: next)
    }

    /// Time stands still, except for the limit that a seat gives its own release.
    @Test func nothingWaitsForAWindowWhoseReleaseHangs() async throws {
        let backend = SeatwiseBackend(), h = try Harness([backend]), window = Fixture.agentWindow
        let seat = try await h.seat(), other = try await h.seat(leasing: Fixture.otherAgentWindow)
        defer { backend[seat].goOn.fire() }
        let ending = Task { await h.host.endLeaseIfDenied(Fixture.candidate(window, nil)) }
        try await wait(backend[seat].entered)
        h.clock.advance(by: Fixture.limits.releaseTimeout)
        #expect(try await within { await ending.value })
        try await h.windowClosed(window)
        #expect(try await within { await h.host.snapshot().stuckInput } == [window: [backend.kind]])

        try await h.stop()
        try await h.resume()
        backend[other].goOn.fire()
        #expect(try await h.close(other) == .closed(unreleased: []))
        let closing = Task { try await h.close(seat) }
        try await within { await h.clock.waitForSleepers(1) }
        h.clock.advance(by: Fixture.limits.releaseTimeout)
        #expect(try await within { try await closing.value } == .closed(unreleased: [backend.kind]))
        #expect(try await within { await h.host.snapshot().leaving } == [window])
    }
}

/// Holds the release of each seat by itself.
private final class SeatwiseBackend: InputBackend {
    struct Release {
        let entered = Signal(), goOn = Signal()
    }

    let kind = BackendKind.accessibility
    private let releases = Mutex<[SeatID: Release]>([:])

    subscript(seat: SeatID) -> Release {
        releases.withLock { releases in
            let release = releases[seat] ?? Release()
            releases[seat] = release
            return release
        }
    }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { nil }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        throw .notDispatched(.unsupported)
    }

    func releaseAll(seat: SeatID) async {
        self[seat].entered.fire()
        await self[seat].goOn.wait()
    }
}
