import SeatCore
import Synchronization
import Testing
@testable import SeatEngine

private let click = Fixture.click
private let verifiedClick = Fixture.verifiedClick
private let pointerDrag = Fixture.pointerDrag

private struct NamedRisk: RiskClassifier {
    let level: RiskLevel
    let identity: @Sendable () -> String
    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        RiskAssessment(level: level, label: "Send", identity: identity(), surroundings: .none)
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

    /// The prompt can answer for a human who denied the same a short time ago.
    @Test func aDenialWithoutAQuestionIsToldApart() async throws {
        let backend = FakeBackend(.accessibility)
        for (answer, outcome) in [(ConfirmationAnswer.denied, ActionReceipt.Outcome.denied(.risk(.risky))), (.deniedBefore, .deniedBefore(.risk(.risky)))] {
            let h = try Harness([backend], classifier: FixedRisk(level: .risky), gate: RecordingGate(answer))
            #expect(try await h.perform(click, try await h.seat()).outcome == outcome)
        }
        #expect(backend.performCount == 0)
    }

    @Test func declaredRiskCanOnlyRaiseTheLevel() async throws {
        let backend = FakeBackend(.accessibility)
        let risky = try Harness([backend], classifier: FixedRisk(level: .risky))
        #expect(try await risky.perform(click, try await risky.seat(), risk: .safe).outcome == .denied(.risk(.risky)))

        let safe = try Harness([backend], classifier: FixedRisk(level: .safe))
        #expect(try await safe.perform(click, try await safe.seat(), risk: .risky).outcome == .denied(.risk(.risky)))
        #expect(backend.performCount == 0)
    }

    @Test func anActionThatItsRatingRulesOutIsRefusedWithoutAPrompt() async throws {
        let gate = RecordingGate(), backend = FakeBackend(.accessibility)
        let classifier = ScriptedClassifier([RiskAssessment(level: .risky, identity: "x", refusal: .indistinctElement)])
        let h = try Harness([backend], classifier: classifier, gate: gate)
        #expect(try await h.perform(click, try await h.seat()).outcome == .refused(.indistinctElement))
        #expect(gate.reasons.isEmpty)
        #expect(backend.performCount == 0)
    }

    /// Accessibility cannot do a pointer drag. A known and an unknown target get the same answer.
    @Test(arguments: ["fixed-target", nil] as [String?])
    func nobodyIsAskedAboutWhatNoBackendCanDo(_ identity: String?) async throws {
        let gate = RecordingGate()
        let classifier = ScriptedClassifier([RiskAssessment(level: .risky, identity: identity)])
        let h = try Harness([FakeBackend(.accessibility)], classifier: classifier, gate: gate)
        #expect(try await h.perform(pointerDrag, try await h.seat()).outcome == .refused(.noBackend))
        #expect(gate.reasons.isEmpty)
    }

    @Test func approvedRiskyActionRuns() async throws {
        let h = try Harness([FakeBackend(.accessibility)], classifier: ScriptedClassifier(level: .risky, labels: ["Delete"]), gate: RecordingGate())
        #expect(try await h.perform(click, try await h.seat()).backend == .accessibility)
    }

    /// Otherwise the person approves again and again, and nothing is ever done.
    @Test func whatCameTooLateIsNotAskedAgainWhileItStaysTheSame() async throws {
        let identity = Mutex("x"), gate = RecordingGate()
        let events = FakeBackend(.processEvents, script: FakeBackend.failing(.notDispatched(.lookTooOld)))
        let h = try Harness([events], classifier: NamedRisk(level: .risky) { identity.withLock { $0 } }, gate: gate)
        let seat = try await h.seat()
        for _ in 0..<3 { #expect(try await h.perform(click, seat).outcome == .refused(.lookTooOld)) }
        #expect(gate.reasons.count == 1 && events.performCount == 1)
        identity.withLock { $0 = "y" }
        #expect(try await h.perform(click, seat).outcome == .refused(.lookTooOld))
        #expect(gate.reasons.count == 2, "another control, or the same one after it changed")
    }

    @Test func changedTargetAfterApprovalVoidsIt() async throws {
        let backend = FakeBackend(.accessibility)
        let h = try Harness([backend], classifier: ScriptedClassifier(level: .risky, labels: ["Save", "Delete"]), gate: RecordingGate())

        #expect(try await h.perform(click, try await h.seat()).outcome == .refused(.approvalVoid))
        #expect(backend.performCount == 0)
    }

    /// The driver saw other texts than the approved ones in its own last look.
    @Test(arguments: [(RiskLevel.risky, Refusal.approvalVoid), (.safe, .staleElement)])
    func textsThatChangedForTheDriverVoidAnApproval(level: RiskLevel, refusal: Refusal) async throws {
        let backend = FakeBackend(.accessibility, script: FakeBackend.failing(.notDispatched(.surroundingsChanged)))
        let h = try Harness([backend], classifier: FixedRisk(level: level), gate: RecordingGate())
        #expect(try await h.perform(click, try await h.seat()).outcome == .refused(refusal))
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

@Suite struct Revalidation {
    private let takeover = { FakeBackend(.pointerTakeover, disturbances: [.systemCursor]) }

    @Test func targetChangedDuringTakeoverApprovalIsRefused() async throws {
        let backend = takeover()
        let gate = RecordingGate()
        let classifier = ScriptedClassifier([
            RiskAssessment(level: .safe, label: "Save", identity: "button-save", surroundings: .none),
            RiskAssessment(level: .risky, label: "Delete", identity: "button-delete", surroundings: .none),
        ])
        let h = try Harness([backend], classifier: classifier, gate: gate, guardPolicy: TakeoverPolicy())

        let receipt = try await h.perform(pointerDrag, try await h.seat())
        #expect(receipt.outcome == .refused(.approvalVoid))
        #expect(gate.reasons == [.pointerTakeover])
        #expect(classifier.calls == 2)
        #expect(backend.performCount == 0)
    }

    @Test func riskThatRoseAfterTakeoverApprovalNeedsItsOwnApproval() async throws {
        let backend = takeover()
        let gate = RecordingGate()
        let classifier = ScriptedClassifier([
            RiskAssessment(level: .safe, label: "Drop zone", identity: "zone", surroundings: .none),
            RiskAssessment(level: .risky, label: "Drop zone", identity: "zone", surroundings: .none),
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
            RiskAssessment(level: .unclassified, label: "Send", identity: "button", surroundings: .none),
            RiskAssessment(level: .risky, label: "Send", identity: "button", surroundings: .none),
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
            RiskAssessment(level: .risky, label: "Delete", identity: "row-1", surroundings: .none),
            RiskAssessment(level: .risky, label: "Delete", identity: "row-2", surroundings: .none),
        ])
        let h = try Harness([backend], classifier: classifier, gate: RecordingGate())

        #expect(try await h.perform(click, try await h.seat()).outcome == .refused(.approvalVoid))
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
            RiskAssessment(level: .risky, label: "Send", identity: "button", surroundings: .none), RiskAssessment(level: .risky, label: "Send"),
        ])
        let h = try Harness([backend], classifier: classifier, gate: gate)

        #expect(try await h.perform(click, try await h.seat()).outcome == .refused(.approvalVoid))
        #expect(gate.reasons == [.risk(.risky)])
        #expect(backend.performCount == 0)
    }

    @Test func promptsPerActionAreBounded() async throws {
        let backend = FakeBackend(.accessibility)
        let gate = RecordingGate()
        let classifier = ScriptedClassifier((0..<10).map { RiskAssessment(level: .risky, label: "Pay \($0)", identity: "pay", surroundings: .none) })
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
        let finished = try await within { await events.first { if case .finished = $0.event { true } else { false } }?.event }
        #expect(finished == .finished(receipt))
    }
}
