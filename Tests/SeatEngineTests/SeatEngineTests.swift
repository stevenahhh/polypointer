import SeatCore
import Testing
@testable import SeatEngine

private let click = Fixture.click
private let verifiedClick = Fixture.verifiedClick

@Suite struct Harnessing {
    @Test func withinFailsAnOperationThatIgnoresCancellation() async throws {
        await #expect(throws: TimedOut.self) { try await within(1) { await Signal().wait() } }
    }
}

@Suite struct Leases {
    @Test func secondSeatCannotLeaseAHeldWindow() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        let first = try await h.seat()
        let second = try await h.open()

        await #expect(throws: LeaseError.heldByAnotherSeat) { try await h.lease(Fixture.agentWindow, for: second) }
        _ = try await h.close(first)
        try await h.lease(Fixture.agentWindow, for: second)
        #expect(try await h.leased(second) == Fixture.agentWindow)
    }

    @Test func concurrentRequestsLeaveExactlyOneHolder() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        var seats: [SeatID] = []
        for _ in 0..<EngineLimits.maxSeats { seats.append(try await h.open()) }
        let contenders = seats
        for windowID in UInt32(1)...50 {
            let window = WindowRef(pid: 300, windowID: windowID)
            let winners = try await within {
                await withTaskGroup(of: SeatID?.self) { group in
                    for seat in contenders {
                        group.addTask { (try? await h.engine.lease(Fixture.candidate(window), for: seat)).map { seat } }
                    }
                    return await group.reduce(into: [SeatID]()) { if let seat = $1 { $0.append(seat) } }
                }
            }
            #expect(winners.count == 1)
        }
    }

    @Test func denyListedAppIsRefused() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        let seat = try await h.open()
        await #expect(throws: LeaseError.denied) { try await h.lease(Fixture.agentWindow, "com.apple.keychainaccess", for: seat) }
        #expect(try await h.leased(seat) == nil)
    }

    @Test func windowWithoutBundleIdentifierIsRefused() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        let seat = try await h.open()
        await #expect(throws: LeaseError.unidentifiedApp) { try await h.lease(Fixture.agentWindow, nil, for: seat) }
        #expect(try await h.leased(seat) == nil)
    }

    @Test func anActionForAnotherWindowThanTheLeasedOneIsRefused() async throws {
        let backend = FakeBackend(.accessibility)
        let h = try Harness([backend])
        let seat = try await h.seat()
        try await h.lease(Fixture.otherAgentWindow, for: seat)

        for expected in [Fixture.agentWindow, nil] {
            let receipt = try await within { await h.engine.perform(click, seat: seat, in: expected) }
            #expect(receipt.outcome == .refused(.leaseLost))
        }
        #expect(backend.performCount == 0)
        let receipt = try await within { await h.engine.perform(click, seat: seat, in: Fixture.otherAgentWindow) }
        #expect(receipt.outcome == verifiedClick)
    }

    @Test func closedWindowEndsTheLease() async throws {
        let backend = FakeBackend(.accessibility)
        let h = try Harness([backend])
        let seat = try await h.seat()
        try await h.windowClosed(Fixture.agentWindow)

        #expect(try await h.perform(click, seat).outcome == .refused(.leaseLost))
        #expect(backend.performCount == 0)
        try await h.lease(Fixture.agentWindow, for: try await h.open())
    }

    @Test func cancelledLeaseRequestTakesNoLease() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        let seat = try await h.open()
        let go = Signal()
        let request = Task {
            await go.wait()
            try await h.engine.lease(Fixture.candidate(Fixture.agentWindow), for: seat)
        }
        request.cancel()
        go.fire()
        await #expect(throws: LeaseError.cancelled) { try await within { try await request.value } }
        #expect(try await h.leased(seat) == nil)
        try await h.lease(Fixture.agentWindow, for: try await h.open())
    }
}

@Suite struct BackendSelection {
    @Test func fallsThroughOnlyAfterNotDispatched() async throws {
        let cdp = FakeBackend(.cdp, script: FakeBackend.failing(.notDispatched(.unsupported)))
        let ax = FakeBackend(.accessibility)
        let events = FakeBackend(.processEvents)
        let h = try Harness([events, ax, cdp])
        let seat = try await h.seat()

        let receipt = try await h.perform(click, seat)
        #expect(receipt.outcome == verifiedClick)
        #expect(receipt.backend == .accessibility)
        #expect(cdp.performCount == 1)
        #expect(events.performCount == 0)
        #expect(cdp.releases.isEmpty)
    }

    @Test func neverRetriesAfterDispatchedUnverifiedAndReleasesHeldInput() async throws {
        let seen = Observation("click posted, no state change read back")
        let cdp = FakeBackend(.cdp, script: FakeBackend.failingAfterDispatch(.dispatchedUnverified(seen)))
        let ax = FakeBackend(.accessibility)
        let h = try Harness([cdp, ax])
        let seat = try await h.seat()

        let receipt = try await h.perform(click, seat)
        #expect(receipt.outcome == .uncertain(seen))
        #expect(receipt.backend == .cdp)
        #expect(ax.performCount == 0)
        #expect(cdp.releases == [seat])
    }

    @Test func backendDeadlineNeverFallsThroughAndReleasesHeldInput() async throws {
        let cdp = FakeBackend(.cdp, script: FakeBackend.failingAfterDispatch(.deadline))
        let ax = FakeBackend(.accessibility)
        let h = try Harness([cdp, ax])
        let seat = try await h.seat()

        let receipt = try await h.perform(click, seat)
        #expect(receipt.outcome == .uncertain(Observation("permit deadline passed during dispatch")))
        #expect(receipt.backend == .cdp)
        #expect(ax.performCount == 0)
        #expect(cdp.releases == [seat])
    }

    @Test func backendStoppedNeverFallsThrough() async throws {
        let cdp = FakeBackend(.cdp, script: FakeBackend.failingAfterDispatch(.stopped))
        let ax = FakeBackend(.accessibility)
        let h = try Harness([cdp, ax])
        let seat = try await h.seat()

        let receipt = try await h.perform(click, seat)
        #expect(receipt.outcome == .uncertain(Observation("backend stopped by itself")), "nobody stopped it")
        #expect(ax.performCount == 0)
        #expect(cdp.releases == [seat])
    }

    @Test func deliveryWithoutProofIsUncertain() async throws {
        let seen = Observation("value set, no visible change")
        let ax = FakeBackend(.accessibility) { _, _ in Delivery(proof: .unverified(seen), guardReport: .clean) }
        let h = try Harness([ax])
        let seat = try await h.seat()

        #expect(try await h.perform(.typeText("secret"), seat).outcome == .uncertain(seen))
    }

    @Test(arguments: [(.staleElement, .staleElement), (.windowTooLarge, .windowTooLarge), (.commandGoesElsewhere, .commandGoesElsewhere),
                      (.tabNotSelected, .tabNotSelected), (.ambiguousWindow, .ambiguousWindow), (.tabBar, .tabBar), (.otherControl, .otherControl),
                      (.ignoresBackgroundClicks, .ignoresBackgroundClicks), (.clicksDisturbedPerson, .clicksDisturbedPerson),
                      (.textsNotCompared, .textsNotCompared), (.lookTooOld, .lookTooOld)] as [(NotDispatchedReason, Refusal)])
    func specificReasonSurvivesFallthrough(reason: NotDispatchedReason, refusal: Refusal) async throws {
        let ax = FakeBackend(.accessibility, script: FakeBackend.failing(.notDispatched(reason)))
        let events = FakeBackend(.processEvents, script: FakeBackend.failing(.notDispatched(.unsupported)))
        let h = try Harness([ax, events])
        let seat = try await h.seat()

        #expect(try await h.perform(.click(.element(ElementRef(token: "e1"))), seat).outcome == .refused(refusal))
    }

    @Test func html5DragNeverUsesAccessibility() async throws {
        let ax = FakeBackend(.accessibility)
        let h = try Harness([ax])
        let seat = try await h.seat()
        let drag = Intent.drag(from: .point(WindowPoint(x: 1, y: 1)), to: .point(WindowPoint(x: 9, y: 9)), kind: .html5)

        #expect(try await h.perform(drag, seat).outcome == .refused(.noBackend))
        #expect(ax.performCount == 0)
    }
}
