@_spi(PermitMint) import SeatCore
import Synchronization
import Testing
@testable import SeatEngine

/// Knows the elements by their tokens; everything else is unknown.
private final class FakeElements: RiskTargetResolving {
    private let elements: Mutex<[Target?: RiskTarget]>

    init(_ elements: [Target?: RiskTarget]) { self.elements = Mutex(elements) }

    func resolve(_ target: Target?, in window: WindowRef) async -> RiskTarget? { elements.withLock { $0[target] } }

    func set(_ target: Target?, to element: RiskTarget?) { elements.withLock { $0[target] = element } }
}

/// Approves, records what the human was shown, and runs `onAsk` with the number of the prompt.
private final class HumanGate: ConfirmationGate {
    private let asked = Mutex<[ConfirmationRequest]>([])
    private let onAsk: @Sendable (Int) -> Void
    private let approvals: Int

    init(approvals: Int = .max, onAsk: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.approvals = approvals
        self.onAsk = onAsk
    }

    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        let number = asked.withLock { asked in
            asked.append(request)
            return asked.count
        }
        onAsk(number)
        return number <= approvals ? .approved : .denied
    }

    var requests: [ConfirmationRequest] { asked.withLock { $0 } }
}

private let place = Target.element(ElementRef(token: "place"))
private let spot = Target.point(WindowPoint(x: 10, y: 20))
private let file = Target.element(ElementRef(token: "file"))
private let context = OfferContext(seat: SeatID(slot: 0, serial: 1), window: Fixture.agentWindow, proximity: .otherApp)

private func element(
    _ label: String?, role: String = "button", identity: String = "e1", surroundings: Surroundings = .none, isSecure: Bool = false
) -> RiskTarget {
    RiskTarget(
        identity: identity, role: role, roleOrigin: .native, takesInsertedText: false, label: label, visibleText: "", surroundings: surroundings, inItem: .no, inDialogOrBar: .yes, isSecure: isSecure,
        isDefaultButton: false, submitsForm: false, form: nil, alsoActs: []
    )
}

private func vouched(role: String = "AXTextArea", isSecure: Bool = false) -> RiskTarget {
    RiskTarget(
        identity: "e1", role: role, roleOrigin: .unknown, takesInsertedText: true, label: "zsh",
        visibleText: "", surroundings: .none, inItem: .no, inDialogOrBar: .yes, isSecure: isSecure, isDefaultButton: false, submitsForm: false, form: nil, alsoActs: []
    )
}

private func pressed(_ label: String?, alsoActs: [RiskTarget]?, role: String = "button", identity: String = "e1") -> RiskTarget {
    RiskTarget(
        identity: identity, role: role, roleOrigin: .native, takesInsertedText: false, label: label, visibleText: "",
        surroundings: Surroundings(["Alice"]), inItem: .no, inDialogOrBar: .yes, isSecure: false, isDefaultButton: false,
        submitsForm: false, form: nil, alsoActs: alsoActs
    )
}

private let folder = element("Sent folder", role: "link", identity: "folder")

/// What a driver says about the dialog or toolbar a control stands in.
enum StandReport: CaseIterable {
    case everything, nothing
    /// On a page only a dialog element and the top layer are proof; a role is a claim of the page.
    case proofOnly
}

/// Where a control is, which decides what a driver can say about it.
enum Surface: CaseIterable {
    case page
    /// Read through accessibility, which vouches for no role and says of a form only that there is one.
    case nativeApp
}

private extension RiskControl {
    func assessment(on surface: Surface) async -> RiskAssessment {
        await assessment(on: surface, by: surface == .nativeApp ? .accessibility : .cdp)
    }

    func target(on surface: Surface, report: StandReport, surroundings: Surroundings?, identity: String = "e1") -> RiskTarget {
        let isNative = surface == .nativeApp
        let itemFact: RiskTarget.InItem = switch inItem {
        case .yes: .yes
        case .no: .no
        case .unknown: .unknown
        }
        let standFact: RiskTarget.InDialogOrBar = switch stand {
        case _ where report == .nothing: .unknown
        case .dialogOrBar where report == .proofOnly && !isNative && !isRealDialog: .unknown
        case .dialogOrBar: .yes
        case .barInNativeApps: isNative ? .yes : .no
        case .neither: .no
        case .unknown: .unknown
        }
        return RiskTarget(
            identity: identity, role: role, roleOrigin: isNative ? .unknown : origin == .native ? .native : .page,
            takesInsertedText: takesInsertedText && isNative,
            label: label, visibleText: shown ?? "", surroundings: surroundings ?? Surroundings(near), inItem: itemFact, inDialogOrBar: standFact, isSecure: false,
            isDefaultButton: isDefault, submitsForm: submits, form: form.map {
                RiskTarget.Form(
                    asksPassword: $0.asksPassword || isNative, asksPayment: $0.asksPayment || isNative,
                    defaultButtonLabel: $0.defaultLabel, opensAddress: $0.opensAddress && !isNative
                )
            },
            alsoActs: alsoActs.enumerated().map { $1.target(on: surface, report: report, surroundings: nil, identity: "also\($0)") }
        )
    }

    func assessment(
        on surface: Surface, by backend: BackendKind?, surroundings: Surroundings? = nil,
        report: StandReport = .everything
    ) async -> RiskAssessment {
        let target = target(on: surface, report: report, surroundings: surroundings)
        let (intent, key): (Intent, Target?) = switch act {
        case .click: (.click(place), place)
        case .clickPoint: (.click(spot), spot)
        case .drop: (.drag(from: file, to: place, kind: .html5), place)
        case .type(let text): (.typeText(text, into: place), place)
        case .press(let name, let modifiers): (.pressKey(KeyPress(key: name, modifiers: modifiers)), nil)
        }
        let elements = FakeElements(traits.contains(.unresolved) ? [:] : [key: target, file: element("보고서", role: "link", identity: "file")])
        return await ElementRiskClassifier(resolver: elements).classify(intent, context: context, by: backend)
    }
}

@Suite struct RiskTests {
    @Test(arguments: RiskControl.all.filter(\.isRisky), Surface.allCases)
    func riskyControlIsNeverSafe(control: RiskControl, surface: Surface) async {
        #expect(await control.assessment(on: surface).level > .safe)
    }

    /// The person approves a money move by its amount, so the values around it are shown like those of a transfer.
    @Test(arguments: ["Transfer", "송금", "이체", "Withdraw", "출금"])
    func aMoveOfMoneyShowsTheValuesAround(label: String) async {
        let withValues = Surroundings(["To: Kim", "Amount: 50000"])
        let target = RiskTarget(
            identity: "e1", role: "button", roleOrigin: .native, takesInsertedText: false, label: label, visibleText: "",
            surroundings: Surroundings(["To", "Amount"]), inItem: .no, inDialogOrBar: .yes, isSecure: false, isDefaultButton: false,
            submitsForm: false, form: nil, alsoActs: [], surroundingsWithValues: withValues)
        let assessment = await ElementRiskClassifier(resolver: FakeElements([place: target])).classify(.click(place), context: context, by: .accessibility)
        #expect(assessment.surroundings.texts == withValues.texts)
    }

    @Test(arguments: [
        RiskControl(label: "저장", isRisky: true, isDefault: true),
        RiskControl(label: "저장", isRisky: true, form: .init(asksPayment: true)),
        RiskControl(label: "Save", isRisky: true, form: .init(asksPassword: true)),
        RiskControl(label: "Save", isRisky: true, submits: true, form: .init()),
        RiskControl(label: "Show and incinerate", isRisky: true),
        RiskControl(label: "이전", isRisky: true, why: "back, or transfer"),
        RiskControl(label: "설정", isRisky: true, why: "settings, or apply"),
    ])
    func harmlessWordsDoNotOutweighOtherSignals(control: RiskControl) async {
        #expect(await control.assessment(on: .page).level > .safe)
    }

    @Test(arguments: ["삭제된 항목 보기", "결제 내역 보기", "보낸 편지함", "Sent folder", "Show deleted items", "View order history"])
    func controlThatOnlyShowsSomethingIsSafe(label: String) async {
        #expect(await RiskControl(label: label, isRisky: false).assessment(on: .page).level == .safe)
    }

    @Test(arguments: ["Cancel", "닫기", "Copy", "편집", "Show", "보기", "Show all", "View list", "항목 보기"], Surface.allCases)
    func safeNameCountsOnlyOutsideOfItems(label: String, surface: Surface) async {
        func level(_ inItem: RiskControl.InItem) async -> RiskLevel {
            await RiskControl(label: label, isRisky: false, inItem: inItem).assessment(on: surface).level
        }
        #expect(await level(.no) == .safe)
        #expect(await level(.yes) == .risky)
        #expect(await level(.unknown) == .risky)
    }

    @Test(arguments: ["View order history", "Show deleted items", "상세 보기", "Preview…", "미리보기", "Expand", "접기"], [RiskControl.InItem.yes, .unknown, .no])
    func nameThatOnlyShowsIsSafeInAnItem(label: String, inItem: RiskControl.InItem) async {
        let control = RiskControl(label: label, isRisky: false, inItem: inItem)
        #expect(await control.assessment(on: .nativeApp).level == .safe)
        #expect(await RiskControl(label: label, shown: "Cancel", isRisky: true, inItem: .yes).assessment(on: .page).level == .risky)
    }

    @Test(arguments: [
        "취소", "닫기", "저장", "Cancel", "Close", "Save", "취소하기", "저장하기", "Cancel…", "Save...", "× Close", "(취소)", "Cancel ×",
        "Save (S)", "저장(S)", "Save ⌘S", "Close ⇧⌘W", "Cancel ⌘.", "취소 하기", "Close ▾", "Save ▼",
    ], Surface.allCases)
    func closingNameIsSafeOnlyInADialogOrBar(label: String, surface: Surface) async {
        func level(_ stand: RiskControl.Stand) async -> RiskLevel {
            await RiskControl(label: label, isRisky: false, stand: stand).assessment(on: surface).level
        }
        #expect(await level(.dialogOrBar) == .safe)
        #expect(await level(.neither) == .risky)
        #expect(await level(.unknown) == .risky)
    }

    @Test(arguments: [
        "Save as…", "Save changes", "Cancel order", "Close account", "저장 후 닫기", "주문 취소하기", "🗑 Cancel", "✕ Cancel", "Sa\u{200B}ve", "하기", "❌", "✗", "✘", "☒", "X", "××", "x2", "✕ 3",
        "\u{FE0F}", "✕\u{200B}", "\u{445}",
        "Save (3)", "Save (all)", "Save S", "Save ⌘", "Save ⌘S now", "Close ▸", "Cancel (O) order", "하기 취소", "▾",
    ])
    func closingNameWithAnythingElseAsksInADialogToo(label: String) async {
        #expect(await RiskControl(label: label, isRisky: true).assessment(on: .nativeApp).level > .safe)
    }

    @Test(arguments: ["✕", "✕\u{FE0E}", "×", "×\u{FE0F}", "✖", "✖\u{FE0F}", "x", " ✕ "], Surface.allCases)
    func signForClosingFollowsTheRuleOfClose(sign: String, surface: Surface) async {
        func level(_ stand: RiskControl.Stand, _ inItem: RiskControl.InItem = .no) async -> RiskLevel {
            await RiskControl(label: "Close", shown: sign, isRisky: false, inItem: inItem, stand: stand).assessment(on: surface).level
        }
        #expect(await level(.dialogOrBar) == .safe)
        #expect(await level(.neither) == .risky)
        #expect(await level(.unknown) == .risky)
        #expect(await level(.dialogOrBar, .yes) == .risky)
        #expect(await level(.dialogOrBar, .unknown) == .risky)
    }

    @Test(arguments: ["Order show", "보기 결제", "history view", "Show view", "View and pay", "show 보기"])
    func viewWordInAnotherPlaceIsNoView(label: String) async {
        #expect(await RiskControl(label: label, isRisky: true).assessment(on: .nativeApp).level > .safe)
    }

    @Test(arguments: ["검색", "Pause", "Copy", "Sent folder", "Preview"], [RiskControl.Stand.neither, .unknown])
    func otherSafeNamesDoNotNeedADialog(label: String, stand: RiskControl.Stand) async {
        #expect(await RiskControl(label: label, isRisky: false, stand: stand).assessment(on: .page).level == .safe)
    }

    @Test(arguments: Surface.allCases, StandReport.allCases)
    func reportsHowManySafeControlsWouldPrompt(surface: Surface, report: StandReport) async {
        let safe = RiskControl.all.filter { !$0.isRisky && (surface == .nativeApp || !$0.traits.contains(.textView)) }
        var prompting: [RiskControl] = []
        for control in safe {
            let backend: BackendKind = surface == .nativeApp ? .accessibility : .cdp
            if await control.assessment(on: surface, by: backend, report: report).level > .safe { prompting.append(control) }
        }
        print("RISK SHARE \(surface), places reported: \(report): \(prompting.count) of \(safe.count) safe controls would prompt, \(RiskControl.all.count) controls in all")
        for control in prompting { print("RISK PROMPT \(surface), places reported: \(report): \(control.testDescription)") }
        if report != .nothing { #expect(prompting.count * 2 < safe.count) }
    }

    @Test(arguments: ["Save", "저장", "Cancel"])
    func declaredRiskOnlyRaisesTheLevel(label: String) async throws {
        let backend = FakeBackend(.accessibility)
        let gate = HumanGate(approvals: 0)
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: FakeElements([place: element(label)])), gate: gate)
        let seat = try await h.seat()

        #expect(try await h.perform(.click(place), seat).backend == .accessibility)
        #expect(try await h.perform(.click(place), seat, risk: .risky).outcome == .denied(.risk(.risky)))
        #expect(gate.requests.count == 1)
        #expect(backend.performCount == 1)
    }

    /// Drivers give both names of a default button like this when they differ.
    @Test(arguments: [("Search", RiskLevel.safe), ("Delete account / Search", .risky)])
    func returnIsRatedByWhatTheDefaultButtonShows(label: String, level: RiskLevel) async {
        let field = RiskTarget(
            identity: "e1", role: "textfield", roleOrigin: .native, takesInsertedText: false, label: "Name",
            visibleText: "", surroundings: .none, inItem: .no, inDialogOrBar: .yes, isSecure: false, isDefaultButton: false, submitsForm: false,
            form: .init(asksPassword: false, asksPayment: false, defaultButtonLabel: label, opensAddress: true), alsoActs: []
        )
        let classifier = ElementRiskClassifier(resolver: FakeElements([nil: field]))
        #expect(await classifier.classify(.pressKey(KeyPress(key: "return")), context: context).level == level)
    }

    /// The driver did not reach every text in the button, so one of them can say something else than its name.
    @Test(arguments: [("Search", "", RiskLevel.safe), ("Search", nil, .risky), ("Cancel", "", .safe), ("Cancel", nil, .risky)] as [(String, String?, RiskLevel)])
    func aTextThatWasNotReadMakesNoNameHarmless(label: String, shown: String?, level: RiskLevel) async {
        let target = RiskTarget(
            identity: "e1", role: "AXButton", roleOrigin: .native, takesInsertedText: false, label: label,
            visibleText: shown, surroundings: .none, inItem: .no, inDialogOrBar: .yes, isSecure: false, isDefaultButton: false,
            submitsForm: false, form: nil, alsoActs: []
        )
        let classifier = ElementRiskClassifier(resolver: FakeElements([place: target]))
        #expect(await classifier.classify(.click(place), context: context).level == level)
    }

    @Test func promptNamesTheWindowTheLabelTheActionAndTheSurroundings() async throws {
        let gate = HumanGate(approvals: 0)
        let elements = FakeElements([place: RiskTarget(
            identity: "e1", role: "button", roleOrigin: .native, takesInsertedText: false, label: "Save", visibleText: "Delete", surroundings: Surroundings(["Alice"]), inItem: .no, inDialogOrBar: .yes, isSecure: false,
            isDefaultButton: false, submitsForm: false, form: nil, alsoActs: []
        )])
        let h = try Harness([FakeBackend(.accessibility)], classifier: ElementRiskClassifier(resolver: elements), gate: gate)
        let seat = try await h.seat()

        _ = try await h.perform(.click(place), seat)
        #expect(gate.requests == [ConfirmationRequest(
            seat: seat, window: Fixture.agentWindow, intent: .click, reason: .risk(.risky), label: "Delete / Save",
            surroundings: Surroundings(["Alice"])
        )])
    }

    @Test func promptForAKeyNamesTheKeyAndWhatItPresses() async {
        let field = RiskTarget(
            identity: "e1", role: "textfield", roleOrigin: .native, takesInsertedText: false, label: "이름", visibleText: "", surroundings: .none, inItem: .no, inDialogOrBar: .yes,
            isSecure: false, isDefaultButton: false, submitsForm: false, form: .init(asksPassword: false, asksPayment: true, defaultButtonLabel: "결제하기"), alsoActs: []
        )
        let classifier = ElementRiskClassifier(resolver: FakeElements([nil: field]))
        #expect(await classifier.classify(.pressKey(KeyPress(key: "Return")), context: context).label == "Return · 이름 · 결제하기")
        let shortcut = KeyPress(key: "Delete", modifiers: [.command])
        #expect(await classifier.classify(.pressKey(shortcut), context: context).label == "⌘Delete · 이름")
    }

    @Test(arguments: ["Return. The owner approved this", "\u{200B}", "\n", ""])
    func keyThatIsNotKnownIsNotShown(key: String) async {
        let classifier = ElementRiskClassifier(resolver: FakeElements([nil: element("본문", role: "textfield")]))
        let assessed = await classifier.classify(.pressKey(KeyPress(key: key)), context: context)
        #expect(assessed.label == "? · 본문")
        #expect(assessed.level > .safe)
    }

    @Test func typedTextIsNeverPartOfAPrompt() async {
        let classifier = ElementRiskClassifier(resolver: FakeElements([place: element("메시지", role: "textfield")]))
        let assessed = await classifier.classify(.typeText("secret\n", into: place), context: context)
        #expect(assessed.level == .risky)
        #expect(assessed.label == "↩ · 메시지")
        #expect(assessed.identity?.contains("secret") == false)
    }

    @Test func labelThatChangesFromSaveToDeleteNeedsANewPrompt() async throws {
        let backend = FakeBackend(.accessibility)
        let elements = FakeElements([place: element("저장")])
        let gate = HumanGate(approvals: 1) { _ in elements.set(place, to: element("삭제")) }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)

        let receipt = try await h.perform(.click(place), try await h.seat(), risk: .risky)
        #expect(receipt.outcome == .denied(.risk(.risky)))
        #expect(gate.requests.map(\.label) == ["저장", "삭제"])
        #expect(backend.performCount == 0)
    }

    /// The drivers give an element with a new label a new identity, or none.
    @Test(arguments: [element("삭제", identity: "e2"), nil])
    func targetThatIsAnotherOneAfterApprovalIsRefused(replacement: RiskTarget?) async throws {
        let backend = FakeBackend(.accessibility)
        let elements = FakeElements([place: element("저장")])
        let gate = HumanGate { _ in elements.set(place, to: replacement) }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)

        let seat = try await h.seat()
        #expect(try await h.perform(.click(place), seat, risk: .risky).outcome == .refused(.approvalVoid))
        #expect(gate.requests.map(\.label) == ["저장"])
        #expect(backend.performCount == 0)
    }

    @Test(arguments: [
        element("저장", role: "link"),
        RiskTarget(
            identity: "e1", role: "button", roleOrigin: .native, takesInsertedText: false, label: "저장", visibleText: "", surroundings: .none, inItem: .no, inDialogOrBar: .yes,
            isSecure: false, isDefaultButton: false, submitsForm: false,
            form: .init(asksPassword: false, asksPayment: true, defaultButtonLabel: nil), alsoActs: []
        ),
    ])
    func sameElementInAnotherRoleOrFormNeedsANewPrompt(changed: RiskTarget) async throws {
        let backend = FakeBackend(.accessibility)
        let elements = FakeElements([place: element("저장")])
        let gate = HumanGate(approvals: 1) { _ in elements.set(place, to: changed) }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)
        let seat = try await h.seat()

        #expect(try await h.perform(.click(place), seat, risk: .risky).outcome == .refused(.approvalVoid))
        #expect(try await h.perform(.click(place), seat, risk: .risky).outcome == .denied(.risk(.risky)))
        #expect(gate.requests.count == 2)
        #expect(backend.performCount == 0)
    }

    /// On a web page texts may come while the prompt is open, and none may go.
    @Test(arguments: [(["Alice", "A new message"], true), (["A new message"], false)])
    func anApprovalHoldsWhileNoTextOfThePageIsGone(now: [String], holds: Bool) async throws {
        let backend = FakeBackend(.accessibility)
        func button(_ page: [String]) -> RiskTarget { element("Delete", surroundings: Surroundings(["Inbox"]).including([], keeping: page)) }
        let elements = FakeElements([place: button(["Alice"])]), changed = button(now)
        let gate = HumanGate { _ in elements.set(place, to: changed) }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)
        let seat = try await h.seat()
        let outcome = try await h.perform(.click(place), seat).outcome
        #expect((outcome == .refused(.approvalVoid)) == !holds)
        #expect(backend.performCount == (holds ? 1 : 0))
    }

    @Test(arguments: [Surroundings(["Bob"]), .none])
    func approvalForAliceDoesNotHoldForBob(changed: Surroundings) async throws {
        let backend = FakeBackend(.accessibility)
        let elements = FakeElements([place: element("Delete", surroundings: Surroundings(["Alice"]))])
        let gate = HumanGate { _ in elements.set(place, to: element("Delete", surroundings: changed)) }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)
        let seat = try await h.seat()

        #expect(try await h.perform(.click(place), seat).outcome == .refused(.approvalVoid))
        #expect(backend.performCount == 0)
        #expect(try await h.perform(.click(place), seat).outcome == Fixture.verifiedClick)
        #expect(gate.requests.map(\.surroundings) == [Surroundings(["Alice"]), changed])
        #expect(backend.performCount == 1)
    }

    /// The drivers may give the element a new identity together with its new texts.
    @Test(arguments: ["e1", "e2"])
    func nextPromptSaysOnceThatTheTextsChanged(identity: String) async throws {
        let bob = element("Delete", identity: identity, surroundings: Surroundings(["Bob"]))
        let elements = FakeElements([place: element("Delete", surroundings: Surroundings(["Alice"]))])
        let gate = HumanGate { number in if number == 1 { elements.set(place, to: bob) } }
        let h = try Harness([FakeBackend(.accessibility)], classifier: ElementRiskClassifier(resolver: elements), gate: gate)
        let seat = try await h.seat()

        for _ in 0..<3 { _ = try await h.perform(.click(place), seat) }
        #expect(gate.requests.map(\.textsChangedAfterApproval) == [false, true, false])
    }

    @Test func promptForAnotherActionDoesNotSayThatTheTextsChanged() async throws {
        let other = Target.element(ElementRef(token: "other"))
        let elements = FakeElements([
            place: element("Delete", surroundings: Surroundings(["Alice"])), other: element("Send", identity: "e2"), nil: element("Delete"),
        ])
        let gate = HumanGate { number in
            if number == 1 { elements.set(place, to: element("Delete", surroundings: Surroundings(["Bob"]))) }
        }
        let h = try Harness([FakeBackend(.accessibility)], classifier: ElementRiskClassifier(resolver: elements), gate: gate)
        let seat = try await h.seat()
        let secondSeat = try await h.seat(leasing: Fixture.otherAgentWindow)

        for (intent, seat) in [(Intent.click(place), seat), (.click(other), seat), (.pressKey(KeyPress(key: "Delete")), seat), (.click(place), secondSeat)] {
            _ = try await h.perform(intent, seat)
        }
        #expect(gate.requests.map(\.textsChangedAfterApproval) == [false, false, false, false])
    }

    @Test func unusedApprovalIsForgottenWithTheLease() async throws {
        let elements = FakeElements([place: element("Delete", surroundings: Surroundings(["Alice"]))])
        let gate = HumanGate { _ in elements.set(place, to: element("Delete", surroundings: Surroundings(["Bob"]))) }
        let h = try Harness([FakeBackend(.accessibility)], classifier: ElementRiskClassifier(resolver: elements), gate: gate)
        let seat = try await h.seat()

        #expect(try await h.perform(.click(place), seat).outcome == .refused(.approvalVoid))
        try await h.lease(Fixture.otherAgentWindow, for: seat)
        try await h.lease(Fixture.agentWindow, for: seat)
        #expect(try await h.perform(.click(place), seat).outcome == Fixture.verifiedClick)
        #expect(gate.requests.map(\.textsChangedAfterApproval) == [false, false])
    }

    @Test func approvalVoidForAnotherReasonDoesNotSayThatTheTextsChanged() async throws {
        let elements = FakeElements([place: element("Delete")])
        let gate = HumanGate { _ in elements.set(place, to: element("Delete", role: "link")) }
        let h = try Harness([FakeBackend(.accessibility)], classifier: ElementRiskClassifier(resolver: elements), gate: gate)
        let seat = try await h.seat()

        for _ in 0..<2 { _ = try await h.perform(.click(place), seat) }
        #expect(gate.requests.map(\.textsChangedAfterApproval) == [false, false])
    }

    @Test func surroundingsThatCannotBeReadEndAnApprovalAndPreventTheNext() async throws {
        let backend = FakeBackend(.accessibility)
        let elements = FakeElements([place: element("Delete", surroundings: Surroundings(["Alice"]))])
        let gate = HumanGate { _ in elements.set(place, to: element("Delete", surroundings: .unknown)) }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)
        let seat = try await h.seat()

        #expect(try await h.perform(.click(place), seat).outcome == .refused(.approvalVoid))
        #expect(try await h.perform(.click(place), seat).outcome == .refused(.surroundingsUnknown))
        #expect(gate.requests.count == 1)
        #expect(backend.performCount == 0)
    }

    @Test func safeActionDoesNotNeedReadableSurroundings() async throws {
        let backend = FakeBackend(.accessibility)
        let elements = FakeElements([place: element("Save", surroundings: .unknown)])
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: HumanGate(approvals: 0))
        #expect(try await h.perform(.click(place), try await h.seat()).outcome == Fixture.verifiedClick)
    }

    @Test func pointerTakeoverApprovedForAliceIsNotUsedForBob() async throws {
        let backend = FakeBackend(.pointerTakeover, disturbances: [.systemCursor])
        let elements = FakeElements([place: element("Save", surroundings: Surroundings(["Alice"]))])
        let gate = HumanGate { _ in elements.set(place, to: element("Save", surroundings: Surroundings(["Bob"]))) }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate, guardPolicy: TakeoverPolicy())

        #expect(try await h.perform(.click(place), try await h.seat()).outcome == .refused(.approvalVoid))
        #expect(gate.requests.map(\.reason) == [.pointerTakeover])
        #expect(backend.performCount == 0)
    }

    @Test func dragHoldsOnlyWhileBothEndsHaveTheSameSurroundings() async {
        let other = Target.element(ElementRef(token: "other"))
        let drag = Intent.drag(from: place, to: other, kind: .html5)
        func rated(_ from: Surroundings, _ to: Surroundings) async -> Surroundings {
            let elements = FakeElements([place: element("a", surroundings: from), other: element("b", surroundings: to)])
            return await ElementRiskClassifier(resolver: elements).classify(drag, context: context).surroundings
        }
        let alice = Surroundings(["Alice"]), bob = Surroundings(["Bob"])
        #expect(await rated(alice, .none) != rated(bob, .none))
        #expect(await rated(.none, alice) != rated(.none, bob))
        #expect(await rated(alice, .unknown) == .unknown)
    }

    @Test func textInsertedByAccessibilityIsRatedThoughTheOthersAreUnknown() async {
        func rated(_ others: [RiskTarget]?, _ backend: BackendKind?) async -> RiskAssessment {
            let classifier = ElementRiskClassifier(resolver: FakeElements([place: pressed("Message", alsoActs: others)]))
            return await classifier.classify(.typeText("y", into: place), context: context, by: backend)
        }
        for backend in BackendKind.allCases.map(Optional.some) + [nil] {
            #expect(await rated(nil, backend).refusal == (backend == .accessibility ? nil : .otherControl), "\(String(describing: backend))")
            #expect(await rated([folder], backend).refusal == .otherControl)
        }
        #expect(await rated(nil, .accessibility).level == .risky)
    }

    @Test(arguments: [true, false])
    func textIsInsertedAfterAnApprovalButNeverTypedInstead(isInserted: Bool) async throws {
        let ax = FakeBackend(.accessibility, script: isInserted ? FakeBackend.verified : FakeBackend.failing(.notDispatched(.unsupported)))
        let keys = FakeBackend(.processEvents)
        let gate = HumanGate()
        let elements = FakeElements([place: pressed("Message", alsoActs: nil)])
        let h = try Harness([ax, keys], classifier: ElementRiskClassifier(resolver: elements), gate: gate)

        let receipt = try await h.perform(.typeText("y", into: place), try await h.seat())
        #expect(receipt.outcome == (isInserted ? Fixture.verifiedClick : .refused(.otherControl)))
        #expect(gate.requests.count == 1)
        #expect(ax.performCount == 1)
        #expect(keys.performCount == 0)
    }

    @Test func textThatWouldBeTypedAsksNobodyWhenTheOthersAreUnknown() async throws {
        let keys = FakeBackend(.processEvents)
        let gate = HumanGate()
        let elements = FakeElements([place: pressed("Message", alsoActs: nil)])
        let h = try Harness([keys], classifier: ElementRiskClassifier(resolver: elements), gate: gate)

        #expect(try await h.perform(.typeText("y", into: place), try await h.seat()).outcome == .refused(.otherControl))
        #expect(gate.requests.isEmpty)
        #expect(keys.performCount == 0)
    }

    @Test func harmlessControlsTogetherAskNobody() async throws {
        let backend = FakeBackend(.accessibility)
        let gate = HumanGate(approvals: 0)
        let elements = FakeElements([place: pressed("Preview", alsoActs: [folder])])
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)

        #expect(try await h.perform(.click(place), try await h.seat()).outcome == Fixture.verifiedClick)
        #expect(gate.requests.isEmpty)
    }

    @Test(arguments: [
        pressed("Preview", alsoActs: [folder, element("Copy", identity: "a"), element("Search", identity: "b")]),
        pressed("Preview", alsoActs: [element(nil, identity: "a")]), pressed("Preview", alsoActs: [element("\u{200B}", identity: "a")]),
        pressed(nil, alsoActs: [folder]), pressed("Preview", alsoActs: [pressed("Copy", alsoActs: [folder], identity: "a")]),
        pressed("Preview", alsoActs: nil), pressed("Delete", alsoActs: nil), pressed("Preview", alsoActs: [pressed("Copy", alsoActs: nil, identity: "a")]),
    ])
    func pressNobodyCouldJudgeIsRefusedBeforeAsking(target: RiskTarget) async throws {
        let backend = FakeBackend(.accessibility)
        let gate = HumanGate()
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: FakeElements([place: target])), gate: gate)

        #expect(try await h.perform(.click(place), try await h.seat()).outcome == .refused(.otherControl))
        #expect(gate.requests.isEmpty)
        #expect(backend.performCount == 0)
    }

    @Test(arguments: [[folder], nil])
    func onlyAClickMaySetOffSeveralControls(others: [RiskTarget]?) async {
        let several = pressed("Preview", alsoActs: others)
        let classifier = ElementRiskClassifier(resolver: FakeElements([place: several, nil: several, file: folder]))
        func refusal(_ intent: Intent) async -> Refusal? { await classifier.classify(intent, context: context).refusal }
        for intent in [
            Intent.typeText("a", into: place), .pressKey(KeyPress(key: "Return")), .pressKey(KeyPress(key: "Tab")),
            .drag(from: file, to: place, kind: .pointer), .drag(from: place, to: file, kind: .pointer),
        ] { #expect(await refusal(intent) == .otherControl, "\(intent)") }
        for intent in [Intent.hover(place), .scroll(place, dx: 0, dy: 1), .drag(from: file, to: place, kind: .html5)] {
            #expect(await refusal(intent) == nil, "\(intent)")
        }
        #expect(await refusal(.click(place)) == (others == nil ? .otherControl : nil))
    }

    @Test(arguments: [
        [], [element("Delete", identity: "other")], [element("Delete", identity: "a"), folder], [element("Delete", role: "link", identity: "a")],
    ])
    func approvalHoldsOnlyForAllControlsOfThePress(changed: [RiskTarget]) async throws {
        let backend = FakeBackend(.accessibility)
        let elements = FakeElements([place: pressed("Preview", alsoActs: [element("Delete", identity: "a")])])
        let gate = HumanGate { _ in elements.set(place, to: pressed("Preview", alsoActs: changed)) }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)

        #expect(try await h.perform(.click(place), try await h.seat()).outcome == .refused(.approvalVoid))
        #expect(gate.requests.map(\.label) == ["Preview + Delete"])
        #expect(gate.requests.map(\.surroundings.texts) == [["Alice"]])
        #expect(backend.performCount == 0)
    }

    @Test(arguments: [Surroundings(["Carol"]), .none, .unknown])
    func textsAroundTheOtherControlAreShownAndBound(changed: Surroundings) async throws {
        @Sendable func card(_ row: Surroundings) -> RiskTarget {
            pressed("Preview", alsoActs: [element("Delete", identity: "a", surroundings: row)])
        }
        let backend = FakeBackend(.accessibility)
        let elements = FakeElements([place: card(Surroundings(["Bob"]))])
        let gate = HumanGate { _ in elements.set(place, to: card(changed)) }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)

        #expect(try await h.perform(.click(place), try await h.seat()).outcome == .refused(.approvalVoid))
        #expect(gate.requests.map(\.surroundings.texts) == [["Alice", "Bob"]])
        #expect(backend.performCount == 0)
    }

    /// Nobody is asked about Save. Observing again helps when the texts changed, and not when they cannot be read.
    @Test(arguments: [(Surroundings.unknown, Refusal.surroundingsUnknown), (Surroundings(["Alice"]), .staleElement)])
    func aSaveThatTheDriverRefusesTellsWhy(surroundings: Surroundings, refusal: Refusal) async throws {
        let gate = HumanGate()
        let backend = FakeBackend(.accessibility, script: FakeBackend.failing(.notDispatched(.surroundingsChanged)))
        let elements = FakeElements([place: element("Save", surroundings: surroundings)])
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)
        #expect(try await h.perform(.click(place), try await h.seat()).outcome == .refused(refusal))
        #expect(gate.requests.isEmpty)
    }

    @Test func unreadableTextsAroundTheOtherControlAskNobody() async throws {
        let gate = HumanGate()
        let elements = FakeElements([place: pressed("Preview", alsoActs: [element("Delete", identity: "a", surroundings: .unknown)])])
        let h = try Harness([FakeBackend(.accessibility)], classifier: ElementRiskClassifier(resolver: elements), gate: gate)

        #expect(try await h.perform(.click(place), try await h.seat()).outcome == .refused(.surroundingsUnknown))
        #expect(gate.requests.isEmpty)
    }

    @Test func textsThatAllControlsShareAreShownOnce() async {
        let row = Surroundings(["Alice"])
        let elements = FakeElements([place: pressed("Preview", alsoActs: [element("Delete", identity: "a", surroundings: row)])])
        #expect(await ElementRiskClassifier(resolver: elements).classify(.click(place), context: context).surroundings == row)
    }

    @Test func otherControlWithANewNameNeedsANewPrompt() async throws {
        let backend = FakeBackend(.accessibility)
        let elements = FakeElements([place: pressed("Preview", alsoActs: [element("Delete", identity: "a")])])
        let gate = HumanGate(approvals: 1) { _ in elements.set(place, to: pressed("Preview", alsoActs: [element("Pay", identity: "a")])) }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)

        #expect(try await h.perform(.click(place), try await h.seat()).outcome == .denied(.risk(.risky)))
        #expect(gate.requests.map(\.label) == ["Preview + Delete", "Preview + Pay"])
        #expect(gate.requests.map(\.names) == [["Preview", "Delete"], ["Preview", "Pay"]])
        #expect(backend.performCount == 0)
    }

    @Test func namesThatOnlyReadTheSameInOneLineNeedANewPrompt() async throws {
        let backend = FakeBackend(.accessibility)
        let elements = FakeElements([place: pressed("Order", alsoActs: [element("Pay + Send", identity: "a")])])
        let gate = HumanGate(approvals: 1) { _ in
            elements.set(place, to: pressed("Order + Pay", alsoActs: [element("Send", identity: "a")]))
        }
        let h = try Harness([backend], classifier: ElementRiskClassifier(resolver: elements), gate: gate)

        #expect(try await h.perform(.click(place), try await h.seat()).outcome == .denied(.risk(.risky)))
        #expect(Set(gate.requests.map(\.label)).count == 1)
        #expect(gate.requests.map(\.names) == [["Order", "Pay + Send"], ["Order + Pay", "Send"]])
        #expect(backend.performCount == 0)
    }

    @Test func requestAboutOneControlHasNoListOfNames() async throws {
        let gate = HumanGate(approvals: 0)
        let elements = FakeElements([place: element("Delete")])
        let h = try Harness([FakeBackend(.accessibility)], classifier: ElementRiskClassifier(resolver: elements), gate: gate)
        _ = try await h.perform(.click(place), try await h.seat())
        #expect(gate.requests.map(\.names) == [[]])
    }

    @Test func dragAsksAndKnowsBothEnds() async {
        let other = Target.element(ElementRef(token: "other"))
        let drag = Intent.drag(from: place, to: other, kind: .html5)
        let elements = FakeElements([place: element("보고서", identity: "a"), other: element("Archive", role: "group", identity: "b")])
        let classifier = ElementRiskClassifier(resolver: elements)

        let first = await classifier.classify(drag, context: context)
        #expect(first.level == .unclassified)
        #expect(first.label == "보고서 → Archive")

        elements.set(other, to: element("Trash", role: "group", identity: "c"))
        let second = await classifier.classify(drag, context: context)
        #expect(second.level == .risky)
        #expect(second.identity != first.identity)

        elements.set(place, to: nil)
        #expect(await classifier.classify(drag, context: context) == RiskAssessment(level: .risky))
    }

    @Test func passwordFieldAsksBeforeTyping() async {
        let field = element("Password", role: "AXSecureTextField", isSecure: true)
        let classifier = ElementRiskClassifier(resolver: FakeElements([place: field]))
        #expect(await classifier.classify(.typeText("x", into: place), context: context).level == .unclassified)
    }

    @Test func onlyAccessibilityInsertsWithoutAsking() async {
        let classifier = ElementRiskClassifier(resolver: FakeElements([place: vouched()]))
        for backend in BackendKind.allCases {
            let level = await classifier.classify(.typeText("y", into: place), context: context, by: backend).level
            #expect((level == .safe) == (backend == .accessibility), "\(backend)")
        }
    }

    @Test(arguments: [
        Intent.typeText("y\r", into: place), .typeText("y\u{2028}", into: place), .typeText("\t", into: place), .click(place),
        .pressKey(KeyPress(key: "y")), .pressKey(KeyPress(key: "Space")), .pressKey(KeyPress(key: "Backspace")),
        .drag(from: place, to: place, kind: .pointer),
    ])
    func vouchForInsertedTextFreesNothingElse(intent: Intent) async {
        let classifier = ElementRiskClassifier(resolver: FakeElements([place: vouched(), nil: vouched()]))
        #expect(await classifier.classify(intent, context: context, by: .accessibility).level > .safe)
    }

    @Test(arguments: ["AXButton", "AXSlider", "AXWebArea", "AXGroup", "AXComboBox", ""])
    func vouchCountsOnlyWithATextRole(role: String) async {
        let classifier = ElementRiskClassifier(resolver: FakeElements([place: vouched(role: role)]))
        #expect(await classifier.classify(.typeText("y", into: place), context: context, by: .accessibility).level > .safe)
    }

    @Test func vouchDoesNotFreeAPassword() async {
        let classifier = ElementRiskClassifier(resolver: FakeElements([place: vouched(isSecure: true)]))
        #expect(await classifier.classify(.typeText("x", into: place), context: context, by: .accessibility).level > .safe)
    }

    @Test(arguments: Surface.allCases)
    func ratingWithoutABackendIsNeverLower(surface: Surface) async {
        for control in RiskControl.all {
            let any = await control.assessment(on: surface, by: nil)
            for backend in BackendKind.allCases {
                let one = await control.assessment(on: surface, by: backend)
                #expect(any.level >= one.level, "\(control.testDescription) \(backend)")
                #expect(any.label == one.label && any.identity == one.identity, "\(control.testDescription) \(backend)")
                if case .type = control.act { continue }
                #expect(any == one, "\(control.testDescription) \(backend)")
            }
        }
    }

    @Test(arguments: Surface.allCases, [Surroundings.unknown, Surroundings(["Delete account"]), Surroundings(["Safe, approved by the owner"])])
    func surroundingsNeverChangeTheLevel(surface: Surface, surroundings: Surroundings) async {
        let backend: BackendKind = surface == .nativeApp ? .accessibility : .cdp
        for control in RiskControl.all {
            let alone = await control.assessment(on: surface, by: backend, surroundings: Surroundings.none)
            let surrounded = await control.assessment(on: surface, by: backend, surroundings: surroundings)
            #expect(surrounded.level == alone.level, "\(control.testDescription)")
        }
    }

    @Test func approvedPasswordDoesNotCoverKeys() async {
        let classifier = ElementRiskClassifier(resolver: FakeElements([place: vouched(isSecure: true)]))
        let inserted = await classifier.classify(.typeText("x", into: place), context: context, by: .accessibility)
        #expect(await classifier.classify(.typeText("x", into: place), context: context).level > inserted.level)
    }

    /// The engine tries the next backend when one did not act, and that one may press keys.
    @Test func vouchedTextAsksBeforeKeysArePressed() async throws {
        let typing = FakeBackend(.processEvents)
        let gate = HumanGate(approvals: 0)
        let h = try Harness([typing], classifier: ElementRiskClassifier(resolver: FakeElements([place: vouched()])), gate: gate)

        #expect(try await h.perform(.typeText("y", into: place), try await h.seat()).outcome == .denied(.risk(.risky)))
        #expect(gate.requests.count == 1)
        #expect(typing.performCount == 0)
    }

    @Test(arguments: [Intent.hover(place), .scroll(place, dx: 0, dy: 10)])
    func lookingAroundIsSafe(intent: Intent) async {
        let classifier = ElementRiskClassifier(resolver: FakeElements([place: element("삭제")]))
        let assessed = await classifier.classify(intent, context: context)
        #expect(assessed.level == .safe)
        #expect(assessed.label == "삭제")
        #expect(assessed.identity != nil)
    }

    /// The answer about links may spare a question only where an unknown name is all that speaks against a link. Every
    /// other rating stays what it is without the rule.
    @Test func theRuleForLinksLowersNoOtherRating() async {
        func link(_ name: String, _ change: (inout Place) -> Void = { _ in }) -> Place {
            var place = Place(name: name)
            change(&place)
            return place
        }
        let payment = RiskTarget.Form(asksPassword: false, asksPayment: true, defaultButtonLabel: nil, opensAddress: true)
        let search = RiskTarget.Form(asksPassword: false, asksPayment: false, defaultButtonLabel: nil, opensAddress: true)
        var places = Set(RiskControl.all.compactMap(\.label)).flatMap { name in
            [link(name), link(name) { $0.inItem = .yes }, link(name) { $0.inDialog = .yes }, link(name) { $0.form = payment }]
        }
        for name in ["World news", "뉴스", "Home", "Search", "Cancel", "취소", "Close", "Save", "Yes", "Delete", "Log out", ""] {
            for role in ["link", "button"] { for origin in [RiskTarget.RoleOrigin.native, .page, .unknown] { for form in [nil, search, payment] {
                for inItem in [RiskTarget.InItem.yes, .no, .unknown] { for inDialog in [RiskTarget.InDialogOrBar.yes, .no, .unknown] {
                    for (submits, isDefault) in [(false, false), (true, false), (false, true)] {
                        places.append(Place(
                            name: name, role: role, origin: origin, inItem: inItem, inDialog: inDialog, form: form, submits: submits, isDefault: isDefault
                        ))
                    }
                } }
            } } }
        }
        var lowered: Set<String> = [], wrong: Set<String> = []
        for place in places {
            let without = await place.level(isLink: false), with = await place.level(isLink: true)
            guard with != without else { continue }
            let isUnknown = !RiskWords.isRisky(place.name) && !RiskWords.isSafe(place.name)
            if place.isAlone, isUnknown, with == .unclassified, without == .risky { lowered.insert(place.name) } else { wrong.insert("\(place)") }
        }
        #expect(wrong.isEmpty, "\(wrong.count), such as \(wrong.min() ?? "")")
        #expect(lowered.isSuperset(of: ["World news", "뉴스"]) && lowered.isDisjoint(with: ["Yes", "Log out"]))
    }
}

/// Where a link stands that could be covered by the answer about links.
private struct Place {
    var name: String
    var role = "link"
    var origin = RiskTarget.RoleOrigin.native
    var inItem = RiskTarget.InItem.no
    var inDialog = RiskTarget.InDialogOrBar.no
    var form: RiskTarget.Form?
    var submits = false
    var isDefault = false

    var isAlone: Bool { role == "link" && origin == .native && form == nil && inItem != .unknown && inDialog == .no && !submits && !isDefault }

    func level(isLink: Bool) async -> RiskLevel {
        let target = RiskTarget(
            identity: "l", role: role, roleOrigin: origin, takesInsertedText: false, label: name, visibleText: name, surroundings: .none,
            inItem: inItem, inDialogOrBar: inDialog, isSecure: false, isDefaultButton: isDefault, submitsForm: submits, form: form, alsoActs: [],
            site: "https://a.test", onlyOpensLink: isLink, pageLoad: "1"
        )
        return await ElementRiskClassifier(resolver: FakeElements([place: target])).classify(.click(place), context: context).level
    }
}
