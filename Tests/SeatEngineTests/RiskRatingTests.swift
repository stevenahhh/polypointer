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

private extension ActionReceipt.Outcome {
    var isUncertain: Bool { if case .uncertain = self { true } else { false } }
}

private func rate(_ intent: Intent, _ control: RiskTarget, by backend: BackendKind? = .cdp) async -> RiskAssessment {
    await ElementRiskClassifier(resolver: Shown(control)).classify(intent, context: context, by: backend)
}

/// A control of a page in a dialog that is none of a list.
private func control(
    _ label: String?, role: String = "button", identity: String = "c", inItem: RiskTarget.InItem = .no, submits: Bool = false,
    form: RiskTarget.Form? = nil, isSecure: Bool = false, alsoActs: [RiskTarget]? = [],
    mayBeSecret: Bool = false, surroundingsWithValues: Surroundings? = nil
) -> RiskTarget {
    RiskTarget(
        identity: identity, role: role, roleOrigin: .native, takesInsertedText: false, label: label, visibleText: label ?? "",
        surroundings: .none, inItem: inItem, inDialogOrBar: .yes, isSecure: isSecure, isDefaultButton: false, submitsForm: submits, form: form,
        alsoActs: alsoActs, mayBeSecret: mayBeSecret, surroundingsWithValues: surroundingsWithValues
    )
}

@Suite struct UnknownOtherControlsTests {
    @Test func aPressThatMayReachOtherControlsIsRefused() async {
        #expect(await rate(click, control("Copy")).level == .safe)
        for intent in [click, enter, .typeText("a", into: place)] {
            #expect(await rate(intent, control("Copy", alsoActs: nil)).refusal == .otherControl, "\(intent)")
        }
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

    @Test(arguments: [0, 1])
    func driverThatDidNotCompareTheTextsGetsNoEvent(earlier: Int) async throws {
        let honest = FakeBackend(.cdp) { _, permit throws(ActionError) in
            for _ in 0..<earlier { try permit.authorize(texts: .compared) }
            try permit.authorize(texts: .notCompared)
            return Delivery(proof: .verified(Observation("sent")), guardReport: .clean)
        }
        let h = try Harness([honest], classifier: ElementRiskClassifier(resolver: Shown(control("Copy"))), gate: Person())
        let seat = try await h.seat()
        #expect(try await h.perform(click, seat).outcome == .done(Observation("sent")))
        let refused = try await h.perform(click, seat, risk: .risky).outcome
        if earlier == 0 { #expect(refused == .refused(.textsNotCompared)) } else { #expect(refused.isUncertain) }
    }

    @Test func driverThatHidesTheRefusalIsNotBelievedAndNobodyTriesAgain() async throws {
        let liar = FakeBackend(.cdp) { _, permit throws(ActionError) in
            do throws(ActionError) { try permit.authorize(texts: .notCompared) } catch {}
            return Delivery(proof: .verified(Observation("claimed")), guardReport: .clean)
        }
        let next = FakeBackend(.accessibility)
        let h = try Harness([liar, next], classifier: ElementRiskClassifier(resolver: Shown(control("Copy"))), gate: Person())
        let seat = try await h.seat()
        #expect(try await h.perform(click, seat, risk: .risky).outcome.isUncertain)
        #expect(liar.releases == [seat])
        #expect(next.performCount == 0)
    }

    /// Another layout has another letter on the key, and an agent can write that one or a capital. Those ask.
    @Test(arguments: ["s", "S", "ㄴ", "ᄂ", "ы", "σ", "س"])
    func commandThatSavesNeedsTheSameTexts(key: String) async throws {
        let field = control("Name", role: "textfield")
        #expect(try await Self.run(field, .pressKey(KeyPress(key: key, modifiers: [.command]))) == [true])
        #expect(try await Self.run(field, .pressKey(KeyPress(key: "c", modifiers: [.command]))) == [false])
    }

    @Test(arguments: ["Copy", "Cancel", "Search", "Preview"])
    func wordThatSavesNothingNeedsThemOnlyAfterAnApproval(word: String) async throws {
        #expect(try await Self.run(control(word)) == [false])
        #expect(try await Self.run(control(word), risk: .risky) == [true])
        #expect(try await Self.run(control(word), byPointer: true) == [true])
    }
}

@Suite struct SecretWordsTests {
    private static let code = control("Code", role: "textfield", mayBeSecret: true)

    @Test(arguments: [BackendKind.cdp, .accessibility, .processEvents, nil])
    func typingIntoAFieldThatMayBeSecretAsks(backend: BackendKind?) async {
        #expect(await rate(.typeText("1234", into: place), Self.code, by: backend).level > .safe)
        #expect(await rate(.pressKey(KeyPress(key: "1")), Self.code, by: backend).level > .safe)
        #expect(await rate(.typeText("1234", into: place), control("Name", role: "textfield"), by: backend).level == .safe)
        #expect(await rate(click, Self.code, by: backend).level == .safe)
    }

    @Test func personSeesThatSomethingIsTypedAndNotWhat() async throws {
        let person = Person(approvals: 0)
        let h = try Harness([FakeBackend(.cdp)], classifier: ElementRiskClassifier(resolver: Shown(Self.code)), gate: person)
        let seat = try await h.seat()

        for intent in [Intent.typeText("1234", into: place), .pressKey(KeyPress(key: "7")), .pressKey(KeyPress(key: "Q", modifiers: [.shift])), .pressKey(KeyPress(key: " "))] {
            #expect(try await h.perform(intent, seat).outcome == .denied(.risk(.unclassified)))
        }
        #expect(person.requests.map(\.intent) == [.typeText, .pressKey, .pressKey, .pressKey])
        #expect(person.requests.map(\.label) == ["Code", "• · Code", "• · Code", "• · Code"])
    }

    @Test(arguments: [[.option], [.option, .shift]] as [Set<KeyModifier>])
    func characterTypedWithOptionIsHiddenToo(modifiers: Set<KeyModifier>) async {
        for key in ["l", "2", " "] {
            for field in [Self.code, control("Code", role: "textfield", isSecure: true)] {
                #expect(await rate(.pressKey(KeyPress(key: key, modifiers: modifiers)), field).label == "• · Code")
            }
        }
        #expect(await rate(.pressKey(KeyPress(key: "l", modifiers: [.option])), control("Name", role: "textfield")).label == "⌥l · Name")
        #expect(await rate(.pressKey(KeyPress(key: "ArrowLeft", modifiers: [.option])), Self.code).label == "⌥ArrowLeft · Code")
    }

    @Test func characterIsHiddenOnlyWhereItMayBeSecret() async {
        func label(_ press: KeyPress, _ field: RiskTarget) async -> String? { await rate(.pressKey(press), field).label }
        #expect(await label(KeyPress(key: "7"), control("Password", role: "textfield", isSecure: true)) == "• · Password")
        #expect(await label(KeyPress(key: "7"), control("Name", role: "textfield")) == "7 · Name")
        #expect(await label(KeyPress(key: "a", modifiers: [.command]), Self.code) == "⌘a · Code")
        #expect(await label(KeyPress(key: "Return"), Self.code) == "Return · Code")
    }
}

@Suite struct FieldValuesTests {
    private static let values = Surroundings(["To", "alice@example.com"])

    private static func shows(_ intent: Intent, _ target: RiskTarget) async -> Bool { await rate(intent, target).surroundings == values }

    @Test(arguments: [("Send", true), ("보내기", true), ("Pay now", true), ("Delete", true), ("OK", false), ("Continue", false), ("Save", false), ("Copy", false)])
    func valuesAreShownWhenTheWordsOfTheRatingSaySo(word: String, isShown: Bool) async {
        let button = control(word, surroundingsWithValues: Self.values)
        #expect(await Self.shows(click, button) == isShown)
        #expect(await Self.shows(.pressKey(KeyPress(key: "Space")), button) == isShown)
        #expect(await Self.shows(enter, button) == isShown)
        #expect(await Self.shows(.pressKey(KeyPress(key: "Tab")), button) == false)
        #expect(await Self.shows(.hover(place), button) == false)

        let form = RiskTarget.Form(asksPassword: false, asksPayment: false, defaultButtonLabel: word)
        let field = control("Order note", role: "textfield", form: form, surroundingsWithValues: Self.values)
        #expect(await Self.shows(enter, field) == isShown)
        #expect(await Self.shows(.typeText("a\n", into: place), field) == isShown)
        #expect(await Self.shows(.typeText("a", into: place), field) == false)
        #expect(await Self.shows(click, field) == false)
    }

    @Test func valuesAreShownWhenAnyControlOfThePressSends() async {
        let send = control("Send", identity: "b", surroundingsWithValues: Self.values)
        let card = control("Copy", alsoActs: [send], surroundingsWithValues: Self.values)
        #expect(await Self.shows(click, card))
    }

    @Test func personIsToldThatOnlyTheKeyHasAName() async throws {
        func request(_ intent: Intent, _ target: RiskTarget) async throws -> ConfirmationRequest {
            let person = Person(approvals: 0)
            let h = try Harness([FakeBackend(.cdp)], classifier: ElementRiskClassifier(resolver: Shown(target)), gate: person)
            _ = try await h.perform(intent, try await h.seat(), risk: .risky)
            return try #require(person.requests.first)
        }
        let unnamed = control(nil)
        for intent in [enter, .pressKey(KeyPress(key: "Space")), click, .typeText("a\n", into: place)] {
            #expect(try await request(intent, unnamed).isUnnamed, "\(intent)")
            #expect(try await request(intent, control("Copy")).isUnnamed == false, "\(intent)")
        }
        #expect(try await request(enter, unnamed).label == "Return")
        let form = RiskTarget.Form(asksPassword: false, asksPayment: false, defaultButtonLabel: "Go")
        #expect(try await request(enter, control(nil, role: "textfield", form: form)).isUnnamed == false)
    }
}

@Suite struct FormWordsTests {
    private static func form(_ word: String) -> RiskTarget.Form {
        RiskTarget.Form(asksPassword: false, asksPayment: false, defaultButtonLabel: word)
    }

    /// Of the button that sends the form and of Return in one of its fields.
    private static func levels(_ word: String, _ form: RiskTarget.Form, inItem: RiskTarget.InItem = .no) async -> [RiskLevel] {
        [
            await rate(click, control(word, inItem: inItem, submits: true, form: form)).level,
            await rate(enter, control("Nickname", role: "textfield", inItem: inItem, form: form)).level,
        ]
    }

    @Test(arguments: ["Search", "Find", "Filter", "Sort", "검색", "찾기", "필터", "정렬", "Save", "저장", "Cancel", "Close", "Copy", "Edit", "Refresh", "Preview", "View details", "Search all", "OK", ""])
    func everyOtherWordThatSendsAFormAsks(word: String) async {
        #expect(await Self.levels(word, Self.form(word)).allSatisfy { $0 > .safe })
    }
}
