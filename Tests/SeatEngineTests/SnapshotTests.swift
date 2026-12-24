import SeatCore
import Testing
@testable import SeatEngine

private let click = Fixture.click

@Suite struct Snapshots {
    private func snapshot(_ h: Harness) async throws -> EngineSnapshot { try await within { await h.host.snapshot() } }

    @Test func newEngineHasNothingToShow() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        #expect(try await snapshot(h) == EngineSnapshot(position: 0, isStopped: false, stopEpoch: 0, seats: [], stuckInput: [:]))
    }

    @Test func seatsShowTheirLeaseAndRunningAction() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let first = try await h.seat()
        let second = try await h.open()
        let action = h.start(click, first)
        try await wait(backend.started)
        #expect(try await snapshot(h).seats == [
            .init(id: first, lease: Fixture.agentWindow, runningAction: .click),
            .init(id: second, lease: nil, runningAction: nil),
        ])

        backend.resume.fire()
        _ = try await value(action)
        #expect(try await snapshot(h).seats.first == .init(id: first, lease: Fixture.agentWindow, runningAction: nil))
        _ = try await h.close(first)
        #expect(try await snapshot(h).seats.map(\.id) == [second])
    }

    @Test func stopStateKeepsItsEpochAfterAResume() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        try await h.stop()
        var now = try await snapshot(h)
        #expect(now.isStopped && now.stopEpoch == 1)
        try await h.resume()
        now = try await snapshot(h)
        #expect(!now.isStopped && now.stopEpoch == 1)
    }

    @Test func stuckInputIsShownFromTheFailedReleaseUntilTheReleaseReturns() async throws {
        let gate = Signal(), backend = GestureBackend(releaseGate: gate)
        let h = try Harness([backend])
        let events = h.engine.cursorEvents()
        let seat = try await h.seat()
        let action = h.start(click, seat)
        try await wait(backend.started)
        h.clock.advance(by: Fixture.limits.actionTimeout)
        try await wait(backend.releaseEntered)
        #expect(try await snapshot(h).stuckInput == [:])
        h.clock.advance(by: Fixture.limits.releaseTimeout)
        _ = try await value(action)
        #expect(try await snapshot(h).stuckInput == [Fixture.agentWindow: [.cdp]], "the seat still holds the window")

        try await h.lease(Fixture.otherAgentWindow, for: seat)
        #expect(try await snapshot(h).stuckInput == [Fixture.agentWindow: [.cdp]])
        try await h.windowClosed(Fixture.agentWindow)
        #expect(try await snapshot(h).stuckInput == [Fixture.agentWindow: [.cdp]])
        gate.fire()
        #expect(try await h.vacated(events) == .vacated(seat, Fixture.agentWindow))
        #expect(try await snapshot(h).stuckInput == [:])
    }

    @Test func positionSeparatesOlderFromNewerEvents() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        let events = h.engine.cursorEvents()
        let seat = try await h.open()
        let taken = try await snapshot(h)
        try await h.lease(Fixture.agentWindow, for: seat)
        try await h.stop()
        let updates = try await within {
            var updates: [CursorUpdate] = []
            for await update in events {
                updates.append(update)
                if case .stopped = update.event { break }
            }
            return updates
        }
        #expect(updates.filter { $0.position <= taken.position }.map(\.event) == [.opened(seat)])
        #expect(updates.filter { $0.position > taken.position }.map(\.event) == [
            .leased(seat, Fixture.agentWindow), .stopped(epoch: 1),
        ])
        #expect(updates.map(\.position) == [1, 2, 3])
    }

    @Test func lostEventsLeaveAGapInThePositions() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        let events = h.engine.cursorEvents()
        for _ in 0..<200 {
            try await h.stop()
            try await h.resume()
        }
        let oldest = try await within { await events.first { _ in true } }
        #expect(try #require(oldest).position > 1)
        #expect(try await snapshot(h).position == 400)
    }
}
