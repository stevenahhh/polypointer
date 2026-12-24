@_spi(PermitMint) import SeatCore
import Synchronization
import Testing
@testable import SeatEngine

private let place = Target.element(ElementRef(token: "place"))
private let click = Intent.click(place)
private let enter = Intent.pressKey(KeyPress(key: "Return"))
private let context = OfferContext(seat: SeatID(slot: 0, serial: 1), window: Fixture.agentWindow, proximity: .otherApp)

/// Every question is about the same control, which a test can change.
private final class Shown: RiskTargetResolving {
    private let control: Mutex<RiskTarget>

    init(_ control: RiskTarget) { self.control = Mutex(control) }

    func resolve(_ target: Target?, in window: WindowRef) async -> RiskTarget? { control.withLock { $0 } }

    func change(to other: RiskTarget) { control.withLock { $0 = other } }
}

/// Approves the first requests, keeps all of them, and then runs `onAsk`.
private final class Person: ConfirmationGate {
    private let asked = Mutex<[ConfirmationRequest]>([])
    private let approvals: Int
    private let onAsk: @Sendable () -> Void

    init(approvals: Int = .max, onAsk: @escaping @Sendable () -> Void = {}) {
        self.approvals = approvals
        self.onAsk = onAsk
    }

    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        let number = asked.withLock { asked in
            asked.append(request)
            return asked.count
        }
        onAsk()
        return number <= approvals ? .approved : .denied
    }

    var requests: [ConfirmationRequest] { asked.withLock { $0 } }
}

private func rate(_ intent: Intent, _ control: RiskTarget, by backend: BackendKind? = .cdp) async -> RiskAssessment {
    await ElementRiskClassifier(resolver: Shown(control)).classify(intent, context: context, by: backend)
}

/// A control of a page in a dialog that is none of a list.
private func control(
    _ label: String?, role: String = "button", identity: String = "c", inItem: RiskTarget.InItem = .no, submits: Bool = false,
    form: RiskTarget.Form? = nil, isSecure: Bool = false, alsoActs: [RiskTarget]? = [], unproven: RiskTarget.Unproven? = nil
) -> RiskTarget {
    RiskTarget(
        identity: identity, role: role, roleOrigin: .native, clickHandlers: .none, takesInsertedText: false, label: label, visibleText: label ?? "",
        surroundings: .none, inItem: inItem, inDialogOrBar: .yes, isSecure: isSecure, isDefaultButton: false, submitsForm: submits, form: form,
        alsoActs: alsoActs, unproven: unproven
    )
}

@Suite struct NotProvenTests {
    private static let reasons: [RiskTarget.Unproven] = [.otherParts, .notReadable, .otherAddress, .otherFocus]

    @Test(arguments: reasons)
    func pressThatIsNotProvenAsksAndIsNotRefused(reason: RiskTarget.Unproven) async {
        for others in [nil, []] as [[RiskTarget]?] {
            for intent in [
                click, enter, .pressKey(KeyPress(key: "Space")), .drag(from: place, to: place, kind: .pointer), .drag(from: place, to: place, kind: .html5),
            ] {
                let rated = await rate(intent, control("Copy", alsoActs: others, unproven: reason))
                #expect(rated.refusal == nil && rated.level > .safe && rated.isNotProven, "\(intent)")
            }
        }
        #expect(await rate(click, control("Delete", alsoActs: nil, unproven: reason)).level == .risky)
        #expect(await rate(click, control("Copy", alsoActs: [control("Preview", identity: "b", unproven: reason)])).level > .safe)
    }

    @Test func provenPressIsRatedAsBefore() async {
        #expect(await rate(click, control("Copy")).level == .safe)
        #expect(await rate(click, control("Copy")).isNotProven == false)
        for intent in [click, enter, .typeText("a", into: place)] {
            #expect(await rate(intent, control("Copy", alsoActs: nil)).refusal == .otherControl, "\(intent)")
        }
    }

    @Test func typingDoesNotLookAtTheProof() async {
        let field = control("Name", role: "textfield", alsoActs: nil, unproven: .otherFocus)
        for intent in [Intent.typeText("a", into: place), .pressKey(KeyPress(key: "a")), .pressKey(KeyPress(key: "Space")), .hover(place), .scroll(place, dx: 0, dy: 1)] {
            let rated = await rate(intent, field)
            #expect(rated.level == .safe && rated.refusal == nil && !rated.isNotProven, "\(intent)")
        }
        #expect(await rate(click, field).level > .safe)
    }

    @Test func personIsToldAndCanApproveAControlWithoutAName() async throws {
        let backend = FakeBackend(.cdp)
        let person = Person()
        let unnamed = control(nil, alsoActs: nil, unproven: .notReadable)
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: Shown(unnamed)), gate: person)

        #expect(try await h.perform(click, try await h.seat()).outcome == Fixture.verifiedClick)
        #expect(person.requests.map(\.isNotProven) == [true])
        #expect(person.requests.map(\.label) == [nil])
    }

    @Test(arguments: [true, false])
    func approvalDoesNotCoverAPressThatIsNoLongerProven(wasProven: Bool) async throws {
        let backend = FakeBackend(.cdp)
        let proven = control("Copy"), unproven = control("Copy", alsoActs: nil, unproven: .otherParts)
        let shown = Shown(wasProven ? proven : unproven)
        let person = Person(approvals: 1) { shown.change(to: wasProven ? unproven : proven) }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: shown), gate: person)

        let outcome = try await h.perform(click, try await h.seat(), risk: .risky).outcome
        #expect(outcome == (wasProven ? .denied(.risk(.risky)) : Fixture.verifiedClick))
        #expect(person.requests.map(\.isNotProven) == (wasProven ? [false, true] : [true]))
        #expect(backend.performCount == (wasProven ? 0 : 1))
    }
}

@Suite struct UnchangedTextsTests {
    private final class Seen: Sendable {
        private let values = Mutex<[Bool]>([])
        func add(_ value: Bool) { values.withLock { $0.append(value) } }
        var all: [Bool] { values.withLock { $0 } }
    }

    private static func run(_ control: RiskTarget, _ intent: Intent = click, risk: RiskLevel = .safe, byPointer: Bool = false) async throws -> [Bool] {
        let seen = Seen()
        let backend = FakeBackend(byPointer ? .pointerTakeover : .cdp, disturbances: byPointer ? [.systemCursor] : []) { intent, permit throws(ActionError) in
            seen.add(permit.textsMustBeUnchanged)
            return try await FakeBackend.verified(intent, permit)
        }
        let h = try Harness(
            [backend], classifier: ElementRiskClassifier(resolver: Shown(control)), gate: Person(), guardPolicy: TakeoverPolicy()
        )
        _ = try await h.perform(intent, try await h.seat(), risk: risk)
        return seen.all
    }

    @Test(arguments: ["Save", "저장", "저장하기", "Save…", "Save ⌘S"])
    func wordThatSavesNeedsTheSameTextsWithoutAnApproval(word: String) async throws {
        #expect(try await Self.run(control(word)) == [true])
        #expect(try await Self.run(control(word), .pressKey(KeyPress(key: "Space"))) == [true])
        #expect(try await Self.run(control("Copy", alsoActs: [control(word, identity: "b")])) == [true])
    }

    @Test(arguments: ["Copy", "Cancel", "Search", "Preview"])
    func wordThatSavesNothingNeedsThemOnlyAfterAnApproval(word: String) async throws {
        #expect(try await Self.run(control(word)) == [false])
        #expect(try await Self.run(control(word), risk: .risky) == [true])
        #expect(try await Self.run(control(word), byPointer: true) == [true])
    }
}
