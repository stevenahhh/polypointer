import SeatCore
import Testing
@testable import SeatEngine

private let click = Intent.click(.point(WindowPoint(x: 10, y: 20)))

@Suite struct Leases {
    @Test func secondSeatCannotLeaseAHeldWindow() async throws {
        let engine = try Fixture.engine([FakeBackend(.accessibility)])
        let first = try await Fixture.seat(engine)
        let second = try await engine.openSeat()

        await #expect(throws: LeaseError.heldByAnotherSeat) {
            try await engine.lease(Fixture.candidate(Fixture.agentWindow), for: second)
        }
        await engine.closeSeat(first)
        try await engine.lease(Fixture.candidate(Fixture.agentWindow), for: second)
        #expect(await engine.leasedWindow(for: second) == Fixture.agentWindow)
    }

    @Test func concurrentRequestsLeaveExactlyOneHolder() async throws {
        let engine = try Fixture.engine([FakeBackend(.accessibility)])
        var seats: [SeatID] = []
        for _ in 0..<EngineLimits.maxSeats { seats.append(try await engine.openSeat()) }
        for windowID in UInt32(1)...50 {
            let window = WindowRef(pid: 300, windowID: windowID)
            let winners = await withTaskGroup(of: SeatID?.self) { group in
                for seat in seats {
                    group.addTask { (try? await engine.lease(Fixture.candidate(window), for: seat)).map { seat } }
                }
                return await group.reduce(into: [SeatID]()) { if let seat = $1 { $0.append(seat) } }
            }
            #expect(winners.count == 1)
        }
    }

    @Test func denyListedAppIsRefused() async throws {
        let engine = try Fixture.engine([FakeBackend(.accessibility)])
        let seat = try await engine.openSeat()
        await #expect(throws: LeaseError.denied) {
            try await engine.lease(Fixture.candidate(Fixture.agentWindow, "com.apple.keychainaccess"), for: seat)
        }
        #expect(await engine.leasedWindow(for: seat) == nil)
    }

    @Test func closedWindowEndsTheLease() async throws {
        let backend = FakeBackend(.accessibility)
        let engine = try Fixture.engine([backend])
        let seat = try await Fixture.seat(engine)
        await engine.windowClosed(Fixture.agentWindow)

        let receipt = await engine.perform(click, seat: seat)
        #expect(receipt.outcome == .refused(.leaseLost))
        #expect(backend.performCount == 0)
        let other = try await engine.openSeat()
        try await engine.lease(Fixture.candidate(Fixture.agentWindow), for: other)
    }

    @Test func cancelledLeaseRequestTakesNoLease() async throws {
        let engine = try Fixture.engine([FakeBackend(.accessibility)])
        let seat = try await engine.openSeat()
        let go = Signal()
        let request = Task {
            await go.wait()
            try await engine.lease(Fixture.candidate(Fixture.agentWindow), for: seat)
        }
        request.cancel()
        go.fire()
        await #expect(throws: LeaseError.cancelled) { try await request.value }
        #expect(await engine.leasedWindow(for: seat) == nil)
        let other = try await engine.openSeat()
        try await engine.lease(Fixture.candidate(Fixture.agentWindow), for: other)
    }
}

@Suite struct Seats {
    @Test func atMostFourSeats() async throws {
        let engine = try Fixture.engine([])
        var seats: [SeatID] = []
        for _ in 0..<4 { seats.append(try await engine.openSeat()) }
        await #expect(throws: SeatError.limitReached) { try await engine.openSeat() }

        await engine.closeSeat(seats[1])
        let reopened = try await engine.openSeat()
        #expect(reopened.slot == seats[1].slot)
        #expect(reopened != seats[1])
    }

    @Test func busySeatRefusesASecondAction() async throws {
        let backend = GestureBackend()
        let engine = try Fixture.engine([backend])
        let seat = try await Fixture.seat(engine)

        let first = Task { await engine.perform(click, seat: seat) }
        try await within { await backend.started.wait() }
        let second = await engine.perform(click, seat: seat)
        #expect(second.outcome == .refused(.busy))

        backend.resume.fire()
        let receipt = try await within { await first.value }
        #expect(receipt.outcome == .done(Observation("drop observed")))
    }

    @Test func closeTwiceReleasesOnce() async throws {
        let backends = [FakeBackend(.cdp), FakeBackend(.accessibility)]
        let engine = try Fixture.engine(backends)
        let seat = try await Fixture.seat(engine)

        #expect(await engine.closeSeat(seat) == .closed(unreleased: []))
        #expect(await engine.closeSeat(seat) == .alreadyClosed)
        for backend in backends { #expect(backend.releases == [seat]) }
    }

    @Test func cancelledCloseStillReleases() async throws {
        let backend = FakeBackend(.accessibility)
        let engine = try Fixture.engine([backend])
        let seat = try await Fixture.seat(engine)
        let go = Signal()
        let close = Task {
            await go.wait()
            return await engine.closeSeat(seat)
        }
        close.cancel()
        go.fire()
        #expect(try await within { await close.value } == .closed(unreleased: []))
        #expect(backend.releases == [seat])
        let other = try await engine.openSeat()
        try await engine.lease(Fixture.candidate(Fixture.agentWindow), for: other)
    }
}

@Suite struct BackendSelection {
    @Test func fallsThroughOnlyAfterNotDispatched() async throws {
        let cdp = FakeBackend(.cdp, script: FakeBackend.failing(.notDispatched(.unsupported)))
        let ax = FakeBackend(.accessibility)
        let events = FakeBackend(.processEvents)
        let engine = try Fixture.engine([events, ax, cdp])
        let seat = try await Fixture.seat(engine)

        let receipt = await engine.perform(click, seat: seat)
        #expect(receipt.outcome == .done(Observation("element state changed")))
        #expect(receipt.backend == .accessibility)
        #expect(cdp.performCount == 1)
        #expect(events.performCount == 0)
    }

    @Test func neverRetriesAfterDispatchedUnverified() async throws {
        let seen = Observation("click posted, no state change read back")
        let cdp = FakeBackend(.cdp, script: FakeBackend.failing(.dispatchedUnverified(seen)))
        let ax = FakeBackend(.accessibility)
        let engine = try Fixture.engine([cdp, ax])
        let seat = try await Fixture.seat(engine)

        let receipt = await engine.perform(click, seat: seat)
        #expect(receipt.outcome == .uncertain(seen))
        #expect(receipt.backend == .cdp)
        #expect(ax.performCount == 0)
    }

    @Test func deliveryWithoutProofIsUncertain() async throws {
        let seen = Observation("value set, no visible change")
        let ax = FakeBackend(.accessibility) { _, _ in Delivery(proof: .unverified(seen), guardReport: .clean) }
        let engine = try Fixture.engine([ax])
        let seat = try await Fixture.seat(engine)

        #expect(await engine.perform(.typeText("secret"), seat: seat).outcome == .uncertain(seen))
    }

    @Test func specificReasonSurvivesFallthrough() async throws {
        let ax = FakeBackend(.accessibility, script: FakeBackend.failing(.notDispatched(.staleElement)))
        let events = FakeBackend(.processEvents, script: FakeBackend.failing(.notDispatched(.unsupported)))
        let engine = try Fixture.engine([ax, events])
        let seat = try await Fixture.seat(engine)

        let receipt = await engine.perform(.click(.element(ElementRef(token: "e1"))), seat: seat)
        #expect(receipt.outcome == .refused(.staleElement))
    }

    @Test func html5DragNeverUsesAccessibility() async throws {
        let ax = FakeBackend(.accessibility)
        let engine = try Fixture.engine([ax])
        let seat = try await Fixture.seat(engine)
        let drag = Intent.drag(from: .point(WindowPoint(x: 1, y: 1)), to: .point(WindowPoint(x: 9, y: 9)), kind: .html5)

        #expect(await engine.perform(drag, seat: seat).outcome == .refused(.noBackend))
        #expect(ax.performCount == 0)
    }
}

@Suite struct HumanProtection {
    @Test func humansKeyWindowAllowsOnlyObservation() async throws {
        let backend = FakeBackend(.accessibility)
        let engine = try Fixture.engine([backend], focus: Fixture.agentWindow)
        let seat = try await Fixture.seat(engine)

        let receipt = await engine.perform(click, seat: seat)
        #expect(receipt.outcome == .refused(.wouldDivertHumanInput))
        #expect(receipt.proximity == .sameWindow)
        #expect(backend.performCount == 0)
    }

    @Test func otherWindowOfTheHumansAppIsSameApp() async throws {
        let engine = try Fixture.engine([FakeBackend(.accessibility)], focus: Fixture.humanWindow)
        let seat = try await Fixture.seat(engine, leasing: Fixture.humanSecondWindow)

        let receipt = await engine.perform(click, seat: seat)
        #expect(receipt.proximity == .sameApp)
        #expect(receipt.outcome == .done(Observation("element state changed")))
    }

    @Test func disturbingOffersAreRefusedByTheDefaultPolicy() async throws {
        let focusTaker = FakeBackend(.processEvents, disturbances: [.keyWindow])
        let takeover = FakeBackend(.pointerTakeover, disturbances: [.systemCursor])
        let engine = try Fixture.engine([focusTaker, takeover])
        let seat = try await Fixture.seat(engine)

        #expect(await engine.perform(click, seat: seat).outcome == .refused(.wouldDivertHumanInput))
        let drag = Intent.drag(from: .point(WindowPoint(x: 1, y: 1)), to: .point(WindowPoint(x: 9, y: 9)), kind: .pointer)
        #expect(await engine.perform(drag, seat: seat).outcome == .refused(.needsPointerTakeover))
        #expect(focusTaker.performCount == 0)
        #expect(takeover.performCount == 0)
    }

    @Test func pointerTakeoverNeedsApprovalEachTime() async throws {
        let takeover = FakeBackend(.pointerTakeover, disturbances: [.systemCursor])
        let drag = Intent.drag(from: .point(WindowPoint(x: 1, y: 1)), to: .point(WindowPoint(x: 9, y: 9)), kind: .pointer)

        let denying = try Fixture.engine([takeover], guardPolicy: TakeoverPolicy())
        let deniedSeat = try await Fixture.seat(denying)
        #expect(await denying.perform(drag, seat: deniedSeat).outcome == .refused(.needsPointerTakeover))
        #expect(takeover.performCount == 0)

        let approving = try Fixture.engine([takeover], gate: ApprovingGate(), guardPolicy: TakeoverPolicy())
        let approvedSeat = try await Fixture.seat(approving)
        #expect(await approving.perform(drag, seat: approvedSeat).backend == .pointerTakeover)
    }
}

@Suite struct Risk {
    @Test func defaultGateDeniesUnclassifiedActions() async throws {
        let backend = FakeBackend(.accessibility)
        let engine = SeatEngine(
            backends: [backend], humanFocus: FakeFocus(Fixture.humanWindow),
            denyList: try LeaseDenyList.bundled(), clock: FakeClock(), limits: Fixture.limits
        )
        let seat = try await Fixture.seat(engine)

        #expect(await engine.perform(click, seat: seat).outcome == .denied(.risk(.unclassified)))
        #expect(backend.performCount == 0)
        let scroll = Intent.scroll(.point(WindowPoint(x: 0, y: 0)), dx: 0, dy: 40)
        #expect(await engine.perform(scroll, seat: seat).outcome == .done(Observation("element state changed")))
    }

    @Test func declaredRiskCanOnlyRaiseTheLevel() async throws {
        let backend = FakeBackend(.accessibility)
        let risky = try Fixture.engine([backend], classifier: FixedRisk(level: .risky))
        let riskySeat = try await Fixture.seat(risky)
        #expect(await risky.perform(click, seat: riskySeat, declaredRisk: .safe).outcome == .denied(.risk(.risky)))

        let safe = try Fixture.engine([backend], classifier: FixedRisk(level: .safe))
        let safeSeat = try await Fixture.seat(safe)
        #expect(await safe.perform(click, seat: safeSeat, declaredRisk: .risky).outcome == .denied(.risk(.risky)))
        #expect(backend.performCount == 0)
    }

    @Test func approvedRiskyActionRuns() async throws {
        let engine = try Fixture.engine([FakeBackend(.accessibility)], classifier: FixedRisk(level: .risky), gate: ApprovingGate())
        let seat = try await Fixture.seat(engine)
        #expect(await engine.perform(click, seat: seat).backend == .accessibility)
    }
}

@Suite struct Interruption {
    @Test func stopDuringAGestureInvalidatesThePermit() async throws {
        let backend = GestureBackend()
        let engine = try Fixture.engine([backend])
        let seat = try await Fixture.seat(engine)

        let action = Task { await engine.perform(click, seat: seat) }
        try await within { await backend.started.wait() }
        await engine.stopAll()
        let receipt = try await within { await action.value }
        #expect(receipt.outcome == .stopped(.humanStop))

        backend.resume.fire()
        try await within { await backend.finished.wait() }
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .stopped)
        #expect(backend.releases == [seat])
    }

    @Test func seatWorksAgainAfterStop() async throws {
        let engine = try Fixture.engine([FakeBackend(.accessibility)])
        let seat = try await Fixture.seat(engine)
        await engine.stopAll()
        await engine.stopAll()
        #expect(await engine.perform(click, seat: seat).outcome == .done(Observation("element state changed")))
    }

    @Test func disconnectDuringAnActionReleasesOnce() async throws {
        let backend = GestureBackend(.accessibility)
        let idle = FakeBackend(.processEvents)
        let engine = try Fixture.engine([backend, idle])
        let seat = try await Fixture.seat(engine)

        let action = Task { await engine.perform(click, seat: seat) }
        try await within { await backend.started.wait() }
        #expect(await engine.closeSeat(seat) == .closed(unreleased: []))
        let receipt = try await within { await action.value }
        #expect(receipt.outcome == .stopped(.seatClosed))
        #expect(await engine.closeSeat(seat) == .alreadyClosed)

        backend.resume.fire()
        try await within { await backend.finished.wait() }
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .deadline)
        #expect(backend.releases == [seat])
        #expect(idle.releases == [seat])
        let other = try await engine.openSeat()
        try await engine.lease(Fixture.candidate(Fixture.agentWindow), for: other)
    }

    @Test func stopThenCloseReleasesHeldInputAgainOnClose() async throws {
        let backend = GestureBackend()
        let engine = try Fixture.engine([backend])
        let seat = try await Fixture.seat(engine)

        let action = Task { await engine.perform(click, seat: seat) }
        try await within { await backend.started.wait() }
        await engine.stopAll()
        #expect(await engine.closeSeat(seat) == .closed(unreleased: []))
        #expect(try await within { await action.value }.outcome == .stopped(.humanStop))
        #expect(backend.releases == [seat, seat])
        backend.resume.fire()
        try await within { await backend.finished.wait() }
        #expect(backend.events == ["down"])
    }

    @Test func cancellingTheRequestStopsTheAction() async throws {
        let backend = GestureBackend()
        let engine = try Fixture.engine([backend])
        let seat = try await Fixture.seat(engine)

        let action = Task { await engine.perform(click, seat: seat) }
        try await within { await backend.started.wait() }
        action.cancel()
        #expect(try await within { await action.value }.outcome == .stopped(.cancelled))
        #expect(backend.releases == [seat])
        backend.resume.fire()
        try await within { await backend.finished.wait() }
        #expect(backend.lateError == .deadline)
    }

    @Test func hungBackendIsBoundedByTheDeadline() async throws {
        let clock = FakeClock()
        let backend = GestureBackend()
        let engine = try Fixture.engine([backend], clock: clock)
        let seat = try await Fixture.seat(engine)

        let action = Task { await engine.perform(click, seat: seat) }
        try await within { await backend.started.wait() }
        clock.advance(by: Fixture.limits.actionTimeout)
        let receipt = try await within { await action.value }
        #expect(receipt.outcome == .uncertain(Observation("backend did not return before the deadline")))
        #expect(backend.releases == [seat])

        backend.resume.fire()
        try await within { await backend.finished.wait() }
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .deadline)

        let next = await engine.perform(click, seat: seat)
        #expect(next.outcome == .done(Observation("drop observed")))
    }

    @Test func cursorStreamReportsTheActionLifecycle() async throws {
        let engine = try Fixture.engine([FakeBackend(.accessibility)])
        let events = engine.cursorEvents()
        let seat = try await Fixture.seat(engine)
        let receipt = await engine.perform(click, seat: seat)

        let seen = try await within {
            var seen: [CursorEvent] = []
            for await event in events {
                seen.append(event)
                if case .finished = event { break }
            }
            return seen
        }
        #expect(seen == [
            .opened(seat), .leased(seat, Fixture.agentWindow),
            .acting(seat, Fixture.agentWindow, .click, click.target, .accessibility), .finished(receipt),
        ])
    }
}
