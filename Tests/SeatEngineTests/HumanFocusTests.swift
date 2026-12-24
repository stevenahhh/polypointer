import SeatCore
import Testing
@testable import SeatEngine

private let click = Fixture.click
private let targetApp = Fixture.agentWindow.pid
private let humanApp = Fixture.humanWindow.pid

@Suite struct UnknownFocus {
    @Test(arguments: [HumanFocus.unknown(frontApp: nil), .unknown(frontApp: targetApp)])
    func newActionIsRefusedBeforeAnythingIsAsked(focus: HumanFocus) async throws {
        let backend = FakeBackend(.accessibility)
        let gate = RecordingGate()
        let policy = RecordingPolicy()
        let classifier = ScriptedClassifier(level: .risky, labels: ["Send"])
        let h = try Harness([backend], focus: FakeFocus(focus), classifier: classifier, gate: gate, guardPolicy: policy)

        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .refused(.wouldDivertHumanInput))
        #expect(receipt.proximity == nil)
        #expect(classifier.calls == 0)
        #expect(gate.reasons.isEmpty)
        #expect(policy.proximities.isEmpty)
        #expect(backend.performCount == 0)
    }

    @Test func focusLostFromViewDuringClassificationPromptsNothing() async throws {
        let backend = FakeBackend(.accessibility)
        let gate = RecordingGate()
        let policy = RecordingPolicy()
        let focus = FakeFocus(Fixture.humanWindow)
        let classifier = ScriptedClassifier(level: .risky, labels: ["Send"]) { focus.set(.unknown(frontApp: nil)) }
        let h = try Harness([backend], focus: focus, classifier: classifier, gate: gate, guardPolicy: policy)

        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .refused(.wouldDivertHumanInput))
        #expect(receipt.proximity == nil)
        #expect(gate.reasons.isEmpty)
        #expect(policy.proximities.isEmpty)
        #expect(backend.performCount == 0)
    }

    @Test func focusLostFromViewDuringAnApprovalIsRefused() async throws {
        let backend = FakeBackend(.pointerTakeover, disturbances: [.systemCursor])
        let focus = FakeFocus(Fixture.humanWindow)
        let gate = RecordingGate { focus.set(.unknown(frontApp: targetApp)) }
        let h = try Harness([backend], focus: focus, gate: gate, guardPolicy: TakeoverPolicy())

        let receipt = try await h.perform(click, try await h.seat())
        #expect(gate.reasons == [.pointerTakeover])
        #expect(receipt.outcome == .refused(.wouldDivertHumanInput))
        #expect(receipt.proximity == nil)
        #expect(backend.performCount == 0)
    }

    @Test func humanWithoutAKeyWindowIsKnownAndHarmless() async throws {
        let backend = FakeBackend(.accessibility)
        for (front, expected) in [(nil, Proximity.otherApp), (humanApp, .otherApp), (targetApp, .sameApp)] {
            let h = try Harness([backend], focus: FakeFocus(.noKeyWindow(frontApp: front)))
            let receipt = try await h.perform(click, try await h.seat())
            #expect(receipt.outcome == .done(Observation("element state changed")))
            #expect(receipt.proximity == expected)
        }
    }

    @Test func unknownWindowOfAnotherAppIsHarmless() async throws {
        let h = try Harness([FakeBackend(.accessibility)], focus: FakeFocus(.unknown(frontApp: humanApp)))
        #expect(try await h.perform(click, try await h.seat()).proximity == .otherApp)
    }
}

/// What happens to the focus between two events of one gesture.
@Suite struct FocusDuringAGesture {
    private func gesture(
        sameAppDisturbances: Set<Disturbance> = [], visits: [HumanFocus]
    ) async throws -> (outcome: ActionReceipt.Outcome, events: [String]) {
        let backend = GestureBackend(sameAppDisturbances: sameAppDisturbances)
        let h = try Harness([backend])
        let seat = try await h.seat()
        let action = h.start(click, seat)
        try await wait(backend.started)
        for focus in visits { h.focus.set(focus) }
        backend.resume.fire()
        let receipt = try await value(action)
        #expect(backend.releases == (backend.events == ["down"] ? [seat] : []))
        return (receipt.outcome, backend.events)
    }

    @Test(arguments: [HumanFocus.unknown(frontApp: nil), .unknown(frontApp: targetApp)])
    func unknownEndsItBeforeTheNextEvent(focus: HumanFocus) async throws {
        let ended = try await gesture(visits: [focus])
        #expect(ended.outcome == .stopped(.humanFocusUnknown, eventsPosted: 1))
        #expect(ended.events == ["down"])
    }

    @Test func unknownThatPassedEndsIt() async throws {
        let ended = try await gesture(visits: [.unknown(frontApp: targetApp), .window(Fixture.humanWindow)])
        #expect(ended.outcome == .stopped(.humanFocusUnknown, eventsPosted: 1))
        #expect(ended.events == ["down"])
    }

    @Test func visitToTheTargetEndsIt() async throws {
        let ended = try await gesture(visits: [
            .unknown(frontApp: targetApp), .window(Fixture.agentWindow), .window(Fixture.humanWindow),
        ])
        #expect(ended.outcome == .stopped(.humanTookFocus, eventsPosted: 1))
        #expect(ended.events == ["down"])
    }

    @Test func visitWhereThePlanDidNotFitEndsIt() async throws {
        let visits = [HumanFocus.window(Fixture.otherAgentWindow), .window(Fixture.humanWindow)]
        let ended = try await gesture(sameAppDisturbances: [.keyWindow], visits: visits)
        #expect(ended.outcome == .stopped(.humanTookFocus, eventsPosted: 1))
        #expect(ended.events == ["down"])
    }

    @Test func changesElsewhereLetItFinish() async throws {
        let finished = try await gesture(visits: [
            .unknown(frontApp: humanApp), .window(Fixture.humanSecondWindow), .noKeyWindow(frontApp: humanApp),
            .window(Fixture.otherAgentWindow), .window(Fixture.humanWindow),
        ])
        #expect(finished.outcome == .done(Observation("drop observed")))
        #expect(finished.events == ["down", "up"])
    }

    @Test func visitBeforeAdmissionDoesNotCount() async throws {
        let focus = FakeFocus(Fixture.humanWindow)
        let classifier = ScriptedClassifier(level: .safe, labels: ["OK"]) {
            focus.set(Fixture.agentWindow)
            focus.set(Fixture.humanWindow)
        }
        let h = try Harness([FakeBackend(.accessibility)], focus: focus, classifier: classifier)
        #expect(try await h.perform(click, try await h.seat()).outcome == .done(Observation("element state changed")))
    }

    /// The guard policy runs after the focus was read for admission and before the permit exists.
    @Test func visitWhileTheBackendIsChosenCounts() async throws {
        struct VisitingPolicy: GuardPolicy {
            let focus: FakeFocus

            func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? {
                focus.set(Fixture.agentWindow)
                focus.set(Fixture.humanWindow)
                return .verifyOnly
            }
        }
        let focus = FakeFocus(Fixture.humanWindow)
        let h = try Harness([FakeBackend(.accessibility)], focus: focus, guardPolicy: VisitingPolicy(focus: focus))
        #expect(try await h.perform(click, try await h.seat()).outcome == .stopped(.humanTookFocus, eventsPosted: 0))
    }
}
