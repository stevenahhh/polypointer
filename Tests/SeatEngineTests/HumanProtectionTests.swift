import SeatCore
import Testing
@testable import SeatEngine

private let click = Fixture.click
private let verifiedClick = Fixture.verifiedClick
private let pointerDrag = Fixture.pointerDrag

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
        let gate = RecordingGate { focus.set(Fixture.agentWindow) }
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

        let approving = try Harness([takeover], gate: RecordingGate(), guardPolicy: TakeoverPolicy())
        #expect(try await approving.perform(pointerDrag, try await approving.seat()).backend == .pointerTakeover)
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
