import SeatCore
import Testing
@testable import SeatEngine

private let click = Fixture.click
private let verifiedClick = ActionReceipt.Outcome.done(Observation("element state changed"))
private let pointerDrag = Intent.drag(from: .point(WindowPoint(x: 1, y: 1)), to: .point(WindowPoint(x: 9, y: 9)), kind: .pointer)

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

    @Test func unreleasedInputQuarantinesTheWindowUntilItCloses() async throws {
        let backend = GestureBackend(releaseGate: Signal())
        let h = try Harness([backend])
        let events = h.engine.cursorEvents()
        let seat = try await h.seat()
        let other = try await h.open()

        let closing = Task { try await h.close(seat) }
        try await wait(backend.releaseEntered)
        h.clock.advance(by: Fixture.limits.releaseTimeout)
        #expect(try await within { try await closing.value } == .closed(unreleased: [.cdp]))
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(Fixture.agentWindow, for: other) }
        let stuck = try await within { () -> CursorEvent? in
            for await event in events.map(\.event) { if case .inputStuck = event { return event } }
            return nil
        }
        #expect(stuck == .inputStuck(Fixture.agentWindow, unreleased: [.cdp]))

        try await h.windowClosed(Fixture.agentWindow)
        try await h.lease(Fixture.agentWindow, for: other)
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

    @Test func specificReasonSurvivesFallthrough() async throws {
        let ax = FakeBackend(.accessibility, script: FakeBackend.failing(.notDispatched(.staleElement)))
        let events = FakeBackend(.processEvents, script: FakeBackend.failing(.notDispatched(.unsupported)))
        let h = try Harness([ax, events])
        let seat = try await h.seat()

        #expect(try await h.perform(.click(.element(ElementRef(token: "e1"))), seat).outcome == .refused(.staleElement))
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

@Suite struct HumanProtection {
    @Test func humansKeyWindowAllowsOnlyObservation() async throws {
        let backend = FakeBackend(.accessibility)
        let h = try Harness([backend], focus: FakeFocus(Fixture.agentWindow))
        let seat = try await h.seat()

        let receipt = try await h.perform(click, seat)
        #expect(receipt.outcome == .refused(.wouldDivertHumanInput))
        #expect(receipt.proximity == .sameWindow)
        #expect(backend.performCount == 0)
    }

    @Test func targetBecomingTheKeyWindowDuringClassificationIsRefused() async throws {
        let backend = FakeBackend(.accessibility)
        let focus = FakeFocus(Fixture.humanWindow)
        let classifier = ScriptedClassifier(level: .safe, labels: ["OK"]) { focus.set(Fixture.agentWindow) }
        let h = try Harness([backend], focus: focus, classifier: classifier)

        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .refused(.wouldDivertHumanInput))
        #expect(receipt.proximity == .sameWindow)
        #expect(backend.performCount == 0)
    }

    @Test func targetBecomingTheKeyWindowDuringConfirmationIsRefused() async throws {
        let backend = FakeBackend(.accessibility)
        let focus = FakeFocus(Fixture.humanWindow)
        let gate = ApprovingGate { focus.set(Fixture.agentWindow) }
        let h = try Harness([backend], focus: focus, classifier: FixedRisk(level: .risky), gate: gate)

        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .refused(.wouldDivertHumanInput))
        #expect(receipt.proximity == .sameWindow)
        #expect(backend.performCount == 0)
    }

    @Test func targetBecomingTheKeyWindowMidGestureStopsIt() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        h.focus.set(Fixture.agentWindow)
        backend.resume.fire()
        let receipt = try await value(action)
        #expect(receipt.outcome == .stopped(.humanTookFocus, eventsPosted: 1))
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .stopped)
        #expect(backend.releases == [seat])
    }

    @Test func guardPlanAndReceiptUseTheProximityAtDispatch() async throws {
        let policy = RecordingPolicy()
        let focus = FakeFocus(WindowRef(pid: 999, windowID: 1))
        let classifier = ScriptedClassifier(level: .safe, labels: ["OK"]) { focus.set(Fixture.otherAgentWindow) }
        let h = try Harness([FakeBackend(.accessibility)], focus: focus, classifier: classifier, guardPolicy: policy)

        let receipt = try await h.perform(click, try await h.seat())
        #expect(policy.proximities == [.sameApp])
        #expect(receipt.proximity == .sameApp)
    }

    @Test func otherWindowOfTheHumansAppIsSameApp() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        let seat = try await h.seat(leasing: Fixture.humanSecondWindow)

        let receipt = try await h.perform(click, seat)
        #expect(receipt.proximity == .sameApp)
        #expect(receipt.outcome == verifiedClick)
    }

    @Test func disturbingOffersAreRefusedByTheDefaultPolicy() async throws {
        let focusTaker = FakeBackend(.processEvents, disturbances: [.keyWindow])
        let takeover = FakeBackend(.pointerTakeover, disturbances: [.systemCursor])
        let h = try Harness([focusTaker, takeover])
        let seat = try await h.seat()

        #expect(try await h.perform(click, seat).outcome == .refused(.wouldDivertHumanInput))
        #expect(try await h.perform(pointerDrag, seat).outcome == .refused(.needsPointerTakeover))
        #expect(focusTaker.performCount == 0)
        #expect(takeover.performCount == 0)
    }

    @Test func pointerTakeoverNeedsApprovalEachTime() async throws {
        let takeover = FakeBackend(.pointerTakeover, disturbances: [.systemCursor])

        let denying = try Harness([takeover], guardPolicy: TakeoverPolicy())
        #expect(try await denying.perform(pointerDrag, try await denying.seat()).outcome == .refused(.needsPointerTakeover))
        #expect(takeover.performCount == 0)

        let approving = try Harness([takeover], gate: ApprovingGate(), guardPolicy: TakeoverPolicy())
        #expect(try await approving.perform(pointerDrag, try await approving.seat()).backend == .pointerTakeover)
    }
}

@Suite struct Risk {
    @Test func defaultGateDeniesUnclassifiedActions() async throws {
        let backend = FakeBackend(.accessibility)
        let h = try Harness([backend], classifier: FixedRisk(level: .unclassified), gate: DenyingConfirmationGate())
        #expect(try await h.perform(click, try await h.seat()).outcome == .denied(.risk(.unclassified)))
        #expect(backend.performCount == 0)
    }

    @Test func defaultsRefuseEverythingButHoverAndScroll() async throws {
        let backend = FakeBackend(.accessibility)
        let host = SeatHost(
            backends: [backend], humanFocus: FakeFocus(Fixture.humanWindow),
            denyList: try LeaseDenyList.bundled(), clock: FakeClock(), limits: Fixture.limits
        )
        let seat = try await within { try await host.engine.openSeat() }
        try await within { try await host.engine.lease(Fixture.candidate(Fixture.agentWindow), for: seat) }

        #expect(try await within { await host.engine.perform(click, seat: seat) }.outcome == .refused(.staleElement))
        #expect(backend.performCount == 0)
        let scroll = Intent.scroll(.point(WindowPoint(x: 0, y: 0)), dx: 0, dy: 40)
        #expect(try await within { await host.engine.perform(scroll, seat: seat) }.outcome == verifiedClick)
    }

    @Test func declaredRiskCanOnlyRaiseTheLevel() async throws {
        let backend = FakeBackend(.accessibility)
        let risky = try Harness([backend], classifier: FixedRisk(level: .risky))
        #expect(try await risky.perform(click, try await risky.seat(), risk: .safe).outcome == .denied(.risk(.risky)))

        let safe = try Harness([backend], classifier: FixedRisk(level: .safe))
        #expect(try await safe.perform(click, try await safe.seat(), risk: .risky).outcome == .denied(.risk(.risky)))
        #expect(backend.performCount == 0)
    }

    @Test func approvedRiskyActionRuns() async throws {
        let h = try Harness([FakeBackend(.accessibility)], classifier: ScriptedClassifier(level: .risky, labels: ["Delete"]), gate: ApprovingGate())
        #expect(try await h.perform(click, try await h.seat()).backend == .accessibility)
    }

    @Test func changedTargetAfterApprovalVoidsIt() async throws {
        let backend = FakeBackend(.accessibility)
        let h = try Harness([backend], classifier: ScriptedClassifier(level: .risky, labels: ["Save", "Delete"]), gate: ApprovingGate())

        #expect(try await h.perform(click, try await h.seat()).outcome == .refused(.staleElement))
        #expect(backend.performCount == 0)
    }

    @Test func unansweredConfirmationDenies() async throws {
        let backend = FakeBackend(.accessibility)
        let gate = SilentGate()
        let h = try Harness([backend], classifier: FixedRisk(level: .risky), gate: gate)
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(gate.entered)
        h.clock.advance(by: Fixture.limits.confirmationTimeout)
        #expect(try await value(action).outcome == .denied(.risk(.risky)))
        #expect(backend.performCount == 0)
    }
}

@Suite struct Interruption {
    @Test func stopDuringAGestureInvalidatesThePermit() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        try await h.stop()
        #expect(try await value(action).outcome == .stopped(.humanStop, eventsPosted: 1))
        #expect(backend.releases == [seat])

        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .stopped)
    }

    @Test func stopLatchesUntilTheHostResumes() async throws {
        let backend = FakeBackend(.accessibility)
        let h = try Harness([backend])
        let seat = try await h.seat()
        try await h.stop()
        try await h.stop()

        #expect(try await h.perform(click, seat).outcome == .stopped(.humanStop, eventsPosted: 0))
        #expect(backend.performCount == 0)
        #expect(try await within { await h.engine.isStopped })
        try await h.resume()
        #expect(try await h.perform(click, seat).outcome == verifiedClick)
    }

    @Test func completedGestureInterruptedBeforeReturnSaysItPosted() async throws {
        let backend = GestureBackend(pause: .afterLastEvent)
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        try await h.stop()
        #expect(try await value(action).outcome == .stopped(.humanStop, eventsPosted: 2))
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down", "up"])
    }

    @Test func stopNeverReleasesANewerAction() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let first = h.start(click, seat)
        try await wait(backend.started)
        try await h.stop()
        _ = try await value(first)
        #expect(backend.releases == [seat])

        backend.resume.fire()
        try await wait(backend.finished)
        try await h.resume()
        #expect(try await h.perform(click, seat).outcome == .done(Observation("drop observed")))
        #expect(backend.releases == [seat])
    }

    @Test func disconnectDuringAnActionReleasesOnce() async throws {
        let backend = GestureBackend(.accessibility)
        let idle = FakeBackend(.processEvents)
        let h = try Harness([backend, idle])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        #expect(try await h.close(seat) == .closed(unreleased: []))
        #expect(try await value(action).outcome == .stopped(.seatClosed, eventsPosted: 1))
        #expect(try await h.close(seat) == .alreadyClosed)

        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .deadline)
        #expect(backend.releases == [seat])
        #expect(idle.releases == [seat])
        try await h.lease(Fixture.agentWindow, for: try await h.open())
    }

    @Test func closingTheWindowEndsTheActionOnIt() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        try await h.windowClosed(Fixture.agentWindow)
        #expect(try await value(action).outcome == .stopped(.windowClosed, eventsPosted: 1))
        #expect(backend.releases == [seat])
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .deadline)
    }

    @Test func stopThenCloseReleasesOnStopAndOnClose() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        try await h.stop()
        #expect(try await value(action).outcome == .stopped(.humanStop, eventsPosted: 1))
        #expect(try await h.close(seat) == .closed(unreleased: []))
        #expect(backend.releases == [seat, seat])
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
    }

    @Test func cancellingTheRequestStopsTheAction() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = Task { await h.engine.perform(click, seat: seat) }
        try await wait(backend.started)
        action.cancel()
        #expect(try await within { await action.value }.outcome == .stopped(.cancelled, eventsPosted: 1))
        #expect(backend.releases == [seat])
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.lateError == .deadline)
    }

    @Test func hungBackendIsBoundedByTheDeadline() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        h.clock.advance(by: Fixture.limits.actionTimeout)
        let receipt = try await value(action)
        #expect(receipt.outcome == .uncertain(Observation("backend did not return before the deadline")))
        #expect(receipt.unreleased.isEmpty)
        #expect(backend.releases == [seat])

        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .deadline)
        #expect(try await h.perform(click, seat).outcome == .done(Observation("drop observed")))
    }

    @Test func cursorStreamReportsTheActionLifecycle() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        let events = h.engine.cursorEvents()
        let seat = try await h.seat()
        let receipt = try await h.perform(click, seat)

        let seen = try await within {
            var seen: [CursorEvent] = []
            for await event in events.map(\.event) {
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


@Suite struct Revalidation {
    private let takeover = { FakeBackend(.pointerTakeover, disturbances: [.systemCursor]) }

    @Test func targetChangedDuringTakeoverApprovalIsRefused() async throws {
        let backend = takeover()
        let gate = RecordingGate()
        let classifier = ScriptedClassifier([
            RiskAssessment(level: .safe, label: "Save", identity: "button-save"),
            RiskAssessment(level: .risky, label: "Delete", identity: "button-delete"),
        ])
        let h = try Harness([backend], classifier: classifier, gate: gate, guardPolicy: TakeoverPolicy())

        let receipt = try await h.perform(pointerDrag, try await h.seat())
        #expect(receipt.outcome == .refused(.staleElement))
        #expect(gate.reasons == [.pointerTakeover])
        #expect(classifier.calls == 2)
        #expect(backend.performCount == 0)
    }

    @Test func riskThatRoseAfterTakeoverApprovalNeedsItsOwnApproval() async throws {
        let backend = takeover()
        let gate = RecordingGate()
        let classifier = ScriptedClassifier([
            RiskAssessment(level: .safe, label: "Drop zone", identity: "zone"),
            RiskAssessment(level: .risky, label: "Drop zone", identity: "zone"),
        ])
        let h = try Harness([backend], classifier: classifier, gate: gate, guardPolicy: TakeoverPolicy())

        let receipt = try await h.perform(pointerDrag, try await h.seat())
        #expect(gate.reasons == [.pointerTakeover, .risk(.risky)])
        #expect(receipt.backend == .pointerTakeover)
        #expect(backend.performCount == 1)
    }

    @Test func riskThatRoseAfterARiskApprovalNeedsANewApproval() async throws {
        let backend = FakeBackend(.accessibility)
        let gate = RecordingGate()
        let classifier = ScriptedClassifier([
            RiskAssessment(level: .unclassified, label: "Send", identity: "button"),
            RiskAssessment(level: .risky, label: "Send", identity: "button"),
        ])
        let h = try Harness([backend], classifier: classifier, gate: gate)

        let receipt = try await h.perform(click, try await h.seat())
        #expect(gate.reasons == [.risk(.unclassified), .risk(.risky)])
        #expect(receipt.outcome == verifiedClick)
        #expect(backend.performCount == 1)
    }

    @Test func focusChangeDuringTakeoverApprovalIsRefused() async throws {
        let backend = takeover()
        let focus = FakeFocus(Fixture.humanWindow)
        let gate = RecordingGate { focus.set(Fixture.agentWindow) }
        let h = try Harness([backend], focus: focus, gate: gate, guardPolicy: TakeoverPolicy())

        let receipt = try await h.perform(pointerDrag, try await h.seat())
        #expect(receipt.outcome == .refused(.wouldDivertHumanInput))
        #expect(backend.performCount == 0)
    }

    @Test func sameLevelAndLabelOnAnotherTargetVoidsTheApproval() async throws {
        let backend = FakeBackend(.accessibility)
        let classifier = ScriptedClassifier([
            RiskAssessment(level: .risky, label: "Delete", identity: "row-1"),
            RiskAssessment(level: .risky, label: "Delete", identity: "row-2"),
        ])
        let h = try Harness([backend], classifier: classifier, gate: RecordingGate())

        #expect(try await h.perform(click, try await h.seat()).outcome == .refused(.staleElement))
        #expect(backend.performCount == 0)
    }

    @Test func unknownTargetIsRefusedBeforeARiskPrompt() async throws {
        let backend = FakeBackend(.accessibility)
        let gate = RecordingGate()
        let h = try Harness([backend], classifier: ScriptedClassifier([RiskAssessment(level: .risky, label: "Send")]), gate: gate)

        #expect(try await h.perform(click, try await h.seat()).outcome == .refused(.staleElement))
        #expect(gate.reasons.isEmpty)
        #expect(backend.performCount == 0)
    }

    @Test func unknownTargetIsRefusedBeforeATakeoverPrompt() async throws {
        let backend = takeover()
        let gate = RecordingGate()
        let classifier = ScriptedClassifier([RiskAssessment(level: .safe, label: "Drop zone")])
        let h = try Harness([backend], classifier: classifier, gate: gate, guardPolicy: TakeoverPolicy())

        #expect(try await h.perform(pointerDrag, try await h.seat()).outcome == .refused(.staleElement))
        #expect(gate.reasons.isEmpty)
        #expect(backend.performCount == 0)
    }

    @Test func targetThatBecomesUnknownAfterAnApprovalIsRefused() async throws {
        let backend = FakeBackend(.accessibility)
        let gate = RecordingGate()
        let classifier = ScriptedClassifier([
            RiskAssessment(level: .risky, label: "Send", identity: "button"), RiskAssessment(level: .risky, label: "Send"),
        ])
        let h = try Harness([backend], classifier: classifier, gate: gate)

        #expect(try await h.perform(click, try await h.seat()).outcome == .refused(.staleElement))
        #expect(gate.reasons == [.risk(.risky)])
        #expect(backend.performCount == 0)
    }

    @Test func promptsPerActionAreBounded() async throws {
        let backend = FakeBackend(.accessibility)
        let gate = RecordingGate()
        let classifier = ScriptedClassifier((0..<10).map { RiskAssessment(level: .risky, label: "Pay \($0)", identity: "pay") })
        let h = try Harness([backend], classifier: classifier, gate: gate)

        #expect(try await h.perform(click, try await h.seat()).outcome == .refused(.staleElement))
        #expect(gate.reasons.count == EngineLimits.maxPromptsPerAction)
        #expect(backend.performCount == 0)
    }

    @Test func stoppedEngineClassifiesNothingPromptsNothingAndReportsTheRefusal() async throws {
        let backend = FakeBackend(.accessibility)
        let gate = RecordingGate()
        let classifier = ScriptedClassifier(level: .risky, labels: ["Delete"])
        let h = try Harness([backend], classifier: classifier, gate: gate)
        let events = h.engine.cursorEvents()
        let seat = try await h.seat()
        try await h.stop()

        let receipt = try await h.perform(click, seat)
        #expect(receipt.outcome == .stopped(.humanStop, eventsPosted: 0))
        #expect(classifier.calls == 0)
        #expect(gate.reasons.isEmpty)
        #expect(backend.performCount == 0)
        let finished = try await within { () -> CursorEvent? in
            for await event in events.map(\.event) { if case .finished = event { return event } }
            return nil
        }
        #expect(finished == .finished(receipt))
    }
}

@Suite struct ReleasePath {
    @Test func leaseSwitchAwayFromUnreleasedInputQuarantinesTheWindow() async throws {
        let backend = GestureBackend(releaseGate: Signal())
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
        let stuck = try await within { () -> CursorEvent? in
            for await event in events.map(\.event) { if case .inputStuck = event { return event } }
            return nil
        }
        #expect(stuck == .inputStuck(Fixture.agentWindow, unreleased: [.cdp]))
        try await h.windowClosed(Fixture.agentWindow)
        try await h.lease(Fixture.agentWindow, for: other)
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

    @Test func lateReleaseDoesNotLiftTheQuarantineOfAWindowThatLeftTheSeat() async throws {
        let gate = Signal()
        let hung = GestureBackend(.cdp, releaseGate: gate)
        let h = try Harness([hung])
        let seat = try await h.seat()
        try await hangRelease(of: hung, h, seat)
        try await h.lease(Fixture.otherAgentWindow, for: seat)

        gate.fire()
        #expect(try await h.close(seat) == .closed(unreleased: []))
        let other = try await h.open()
        await #expect(throws: LeaseError.inputNotReleased) { try await h.lease(Fixture.agentWindow, for: other) }
        try await h.lease(Fixture.otherAgentWindow, for: other)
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

@Suite struct GestureGuard {
    @Test func focusMovingToAnotherWindowOfTheTargetAppEndsTheGesture() async throws {
        let backend = GestureBackend(sameAppDisturbances: [.keyWindow])
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        h.focus.set(Fixture.otherAgentWindow)
        backend.resume.fire()
        #expect(try await value(action).outcome == .stopped(.humanTookFocus, eventsPosted: 1))
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .stopped)
        #expect(backend.releases == [seat])
    }

    @Test func focusMoveThatKeepsThePlanValidLetsTheGestureFinish() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        h.focus.set(Fixture.otherAgentWindow)
        backend.resume.fire()
        #expect(try await value(action).outcome == .done(Observation("drop observed")))
        #expect(backend.events == ["down", "up"])
    }

    @Test func backendThatPostedThenClaimsNothingWasDispatchedIsNotBelieved() async throws {
        let liar = FakeBackend(.cdp, script: FakeBackend.failingAfterDispatch(.notDispatched(.unsupported)))
        let ax = FakeBackend(.accessibility)
        let h = try Harness([liar, ax])
        let seat = try await h.seat()

        let receipt = try await h.perform(click, seat)
        #expect(receipt.outcome == .uncertain(Observation("backend reported nothing dispatched after 1 authorized events")))
        #expect(receipt.backend == .cdp)
        #expect(ax.performCount == 0)
        #expect(liar.releases == [seat])
    }
}
