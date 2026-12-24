import SeatCore
import Synchronization
import Testing
@testable import SeatEngine

private let typing = Intent.typeText("y", into: .element(ElementRef(token: "field")))
private let notDispatched = FakeBackend.failing(.notDispatched(.unsupported))

private func field(_ level: RiskLevel, identity: String? = "field") -> RiskAssessment {
    RiskAssessment(level: level, label: "zsh", identity: identity, surroundings: .none)
}

/// Rates for each backend, records for which one it was asked, and tells the closure the number of the call.
private final class PerBackendClassifier: RiskClassifier {
    private let asked = Mutex<[BackendKind?]>([])
    private let rate: @Sendable (BackendKind?, Int) async -> RiskAssessment

    init(_ rate: @escaping @Sendable (BackendKind?, Int) async -> RiskAssessment) { self.rate = rate }

    /// Free only when accessibility inserts the text.
    convenience init() { self.init { backend, _ in field(backend == .accessibility ? .safe : .risky) } }

    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        await classify(intent, context: context, by: nil)
    }

    func classify(_ intent: Intent, context: OfferContext, by backend: BackendKind?) async -> RiskAssessment {
        let number = asked.withLock { asked in
            asked.append(backend)
            return asked.count
        }
        return await rate(backend, number)
    }

    var ratings: [BackendKind?] { asked.withLock { $0 } }
}

/// Offers only while it is switched on.
private final class SwitchedBackend: InputBackend {
    let kind: BackendKind
    private let state: Mutex<(isOn: Bool, performs: Int)>

    init(_ kind: BackendKind, isOn: Bool) {
        self.kind = kind
        state = Mutex((isOn, 0))
    }

    func turn(on: Bool) { state.withLock { $0.isOn = on } }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { state.withLock { $0.isOn } ? Offer() : nil }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        state.withLock { $0.performs += 1 }
        return try await FakeBackend.verified(intent, permit)
    }

    func releaseAll(seat: SeatID) async {}

    var performCount: Int { state.withLock { $0.performs } }
}

@Suite struct BackendRatingTests {
    @Test func insertionByAccessibilityRunsWithoutAPrompt() async throws {
        let ax = FakeBackend(.accessibility)
        let gate = RecordingGate()
        let classifier = PerBackendClassifier()
        let h = try Harness([ax, FakeBackend(.processEvents)], classifier: classifier, gate: gate)

        #expect(try await h.perform(typing, try await h.seat()).outcome == Fixture.verifiedClick)
        #expect(gate.reasons.isEmpty)
        #expect(ax.performCount == 1)
        #expect(classifier.ratings == [nil, .accessibility])
    }

    @Test(arguments: [true, false])
    func fallbackToKeysAsksFirst(isApproved: Bool) async throws {
        let keys = FakeBackend(.processEvents)
        let gate = RecordingGate(isApproved ? .approved : .denied)
        let h = try Harness(
            [FakeBackend(.accessibility, script: notDispatched), keys], classifier: PerBackendClassifier(), gate: gate
        )

        let receipt = try await h.perform(typing, try await h.seat())
        #expect(receipt.outcome == (isApproved ? Fixture.verifiedClick : .denied(.risk(.risky))))
        #expect(gate.reasons == [.risk(.risky)])
        #expect(keys.performCount == (isApproved ? 1 : 0))
    }

    @Test(arguments: [BackendKind.cdp, .processEvents])
    func anotherBackendChosenAfterTheRatingAsks(other: BackendKind) async throws {
        let ax = SwitchedBackend(.accessibility, isOn: true)
        let next = SwitchedBackend(other, isOn: other == .processEvents)
        let classifier = PerBackendClassifier { backend, _ in
            guard backend == .accessibility else { return field(.risky) }
            if other == .cdp { next.turn(on: true) } else { ax.turn(on: false) }
            return field(.safe)
        }
        let h = try Harness([ax, next], classifier: classifier)

        #expect(try await h.perform(typing, try await h.seat()).outcome == .denied(.risk(.risky)))
        #expect(ax.performCount + next.performCount == 0)
        #expect(classifier.ratings == [nil, .accessibility, nil])
    }

    @Test func keysAskWhileAccessibilityIsStillReleasing() async throws {
        let ax = GestureBackend(.accessibility, releaseGate: Signal())
        let keys = FakeBackend(.processEvents)
        let h = try Harness([ax, keys], classifier: PerBackendClassifier())
        let seat = try await h.seat()
        let first = h.start(typing, seat)
        try await wait(ax.started)
        h.clock.advance(by: Fixture.limits.actionTimeout)
        try await wait(ax.releaseEntered)
        h.clock.advance(by: Fixture.limits.releaseTimeout)
        #expect(try await value(first).unreleased == [.accessibility])

        #expect(try await h.perform(typing, seat).outcome == .denied(.risk(.risky)))
        #expect(keys.performCount == 0)
        ax.resume.fire()
    }

    @Test func approvedPasswordAsksAgainBeforeKeys() async throws {
        let keys = FakeBackend(.processEvents)
        let gate = RecordingGate()
        let classifier = PerBackendClassifier { backend, _ in field(backend == .accessibility ? .unclassified : .risky) }
        let h = try Harness([FakeBackend(.accessibility, script: notDispatched), keys], classifier: classifier, gate: gate)

        #expect(try await h.perform(typing, try await h.seat()).outcome == Fixture.verifiedClick)
        #expect(gate.reasons == [.risk(.unclassified), .risk(.risky)])
        #expect(keys.performCount == 1)
    }

    /// Decided on 2026-12-24: the prompt for the keys would have been the same one.
    @Test func approvalOfTextDeclaredRiskyCoversTheFallbackToKeys() async throws {
        let keys = FakeBackend(.processEvents)
        let gate = RecordingGate()
        let h = try Harness(
            [FakeBackend(.accessibility, script: notDispatched), keys], classifier: PerBackendClassifier(), gate: gate
        )

        #expect(try await h.perform(typing, try await h.seat(), risk: .risky).outcome == Fixture.verifiedClick)
        #expect(gate.reasons == [.risk(.risky)])
        #expect(keys.performCount == 1)
    }

    @Test func targetThatIsNoLongerVouchedForAsks() async throws {
        let ax = FakeBackend(.accessibility)
        let h = try Harness([ax], classifier: PerBackendClassifier { _, _ in field(.risky) })

        #expect(try await h.perform(typing, try await h.seat()).outcome == .denied(.risk(.risky)))
        #expect(ax.performCount == 0)
    }

    @Test(arguments: ["other", nil])
    func otherTargetBetweenTheRatingsIsJudgedByItself(identity: String?) async throws {
        let ax = FakeBackend(.accessibility)
        let gate = RecordingGate(.denied)
        let classifier = PerBackendClassifier { _, number in field(.risky, identity: number == 1 ? "field" : identity) }
        let h = try Harness([ax], classifier: classifier, gate: gate)

        let receipt = try await h.perform(typing, try await h.seat())
        #expect(receipt.outcome == (identity == nil ? .refused(.staleElement) : .denied(.risk(.risky))))
        #expect(gate.reasons == (identity == nil ? [] : [.risk(.risky)]))
        #expect(classifier.ratings == [nil, .accessibility])
        #expect(ax.performCount == 0)
    }

    @Test(arguments: ["other", nil])
    func otherTargetAfterAnApprovalIsRefused(identity: String?) async throws {
        let ax = FakeBackend(.accessibility)
        let gate = RecordingGate()
        let classifier = PerBackendClassifier { _, number in number < 3 ? field(.risky) : field(.safe, identity: identity) }
        let h = try Harness([ax], classifier: classifier, gate: gate)

        #expect(try await h.perform(typing, try await h.seat()).outcome == .refused(.approvalVoid))
        #expect(gate.reasons == [.risk(.risky)])
        #expect(ax.performCount == 0)
    }

    @Test(arguments: [(call: 2, acts: true), (call: 4, acts: false)])
    func stopDuringALaterRatingEndsTheAction(call: Int, acts: Bool) async throws {
        let ax = FakeBackend(.accessibility, script: acts ? FakeBackend.verified : notDispatched)
        let keys = FakeBackend(.processEvents)
        let (entered, never) = (Signal(), Signal())
        let classifier = PerBackendClassifier { backend, number in
            if number == call {
                entered.fire()
                await never.wait()
            }
            return field(backend == .accessibility ? .safe : .risky)
        }
        let h = try Harness([ax, keys], classifier: classifier)
        let seat = try await h.seat()
        let action = h.start(typing, seat)
        try await wait(entered)
        try await h.stop()

        #expect(try await value(action).outcome == .stopped(.humanStop, eventsPosted: 0))
        #expect(classifier.ratings.count == call)
        #expect(ax.performCount == (acts ? 0 : 1))
        #expect(keys.performCount == 0)

        try await h.resume()
        _ = try await h.perform(typing, seat)
        #expect(classifier.ratings.dropFirst(call).prefix(2) == [nil, .accessibility])
        never.fire()
    }

    /// A second rating would be safe here, so it would reach the backend.
    @Test(arguments: [
        (typing, Refusal.indistinctElement), (typing, .surroundingsUnknown), (typing, .permissionMissing), (typing, .staleElement),
        (Fixture.click, .otherControl), (.pressKey(KeyPress(key: "y")), .otherControl), (Fixture.pointerDrag, .otherControl),
    ])
    func onlyTypedTextRefusedForAnotherControlIsRatedAgain(intent: Intent, reason: Refusal) async throws {
        let ax = FakeBackend(.accessibility)
        let takeover = FakeBackend(.pointerTakeover)
        let gate = RecordingGate()
        let classifier = PerBackendClassifier { backend, _ in
            backend == nil ? RiskAssessment(level: .risky, refusal: reason) : field(.safe)
        }
        let h = try Harness([ax, takeover], classifier: classifier, gate: gate)

        #expect(try await h.perform(intent, try await h.seat()).outcome == .refused(reason))
        #expect(classifier.ratings == [nil])
        #expect(gate.reasons.isEmpty)
        #expect(ax.performCount + takeover.performCount == 0)
    }

    /// These are rated for the one backend before the refusal, as every text that would ask, and never after it.
    @Test(arguments: [RiskLevel.unclassified, .risky], [true, false])
    func textThatIsDeniedOrCannotBeShownIsNotRatedAfterwards(level: RiskLevel, isShown: Bool) async throws {
        let ax = FakeBackend(.accessibility)
        let keys = FakeBackend(.processEvents)
        let gate = RecordingGate(.denied)
        let classifier = PerBackendClassifier { _, number in
            number > 2 ? field(.safe) : RiskAssessment(
                level: level, label: "Password", identity: "field", surroundings: isShown ? .none : .unknown
            )
        }
        let h = try Harness([ax, keys], classifier: classifier, gate: gate)

        let outcome = try await h.perform(typing, try await h.seat()).outcome
        #expect(outcome == (isShown ? .denied(.risk(level)) : .refused(.surroundingsUnknown)))
        #expect(classifier.ratings == [nil, .accessibility])
        #expect(gate.reasons == (isShown ? [.risk(level)] : []))
        #expect(ax.performCount + keys.performCount == 0)
    }

    @Test func nothingFallsBackAfterAPostedEvent() async throws {
        let keys = FakeBackend(.processEvents)
        let gate = RecordingGate()
        let ax = FakeBackend(.accessibility, script: FakeBackend.failingAfterDispatch(.notDispatched(.unsupported)))
        let h = try Harness([ax, keys], classifier: PerBackendClassifier(), gate: gate)

        let receipt = try await h.perform(typing, try await h.seat())
        guard case .uncertain = receipt.outcome else {
            Issue.record("\(receipt.outcome)")
            return
        }
        #expect(gate.reasons.isEmpty)
        #expect(keys.performCount == 0)
    }

    @Test(arguments: [
        Fixture.click, .pressKey(KeyPress(key: "y")), Fixture.pointerDrag,
        .drag(from: .point(WindowPoint(x: 1, y: 1)), to: .point(WindowPoint(x: 9, y: 9)), kind: .html5),
    ])
    func onlyTypedTextIsRatedForOneBackend(intent: Intent) async throws {
        let classifier = PerBackendClassifier()
        let h = try Harness([FakeBackend(.accessibility), FakeBackend(.pointerTakeover)], classifier: classifier, gate: RecordingGate())

        #expect(try await h.perform(intent, try await h.seat()).outcome == Fixture.verifiedClick)
        #expect(classifier.ratings == [nil, nil])
    }

    @Test(arguments: [1, 2])
    func ratingThatNeverComesIsRefusedInBoundedTime(call: Int) async throws {
        let ax = FakeBackend(.accessibility)
        let (entered, never) = (Signal(), Signal())
        let classifier = PerBackendClassifier { _, number in
            if number == call {
                entered.fire()
                await never.wait()
            }
            return field(.risky)
        }
        let h = try Harness([ax], classifier: classifier, gate: RecordingGate())
        let action = h.start(typing, try await h.seat())
        try await wait(entered)
        h.clock.advance(by: Fixture.limits.actionTimeout)

        #expect(try await value(action).outcome == .refused(.staleElement))
        #expect(classifier.ratings.count == call)
        #expect(ax.performCount == 0)
        never.fire()
    }
}
