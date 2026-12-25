import SeatCore
import SeatEngine
import Synchronization
import Testing
@testable import CaptureDriver
@testable import MCPHost
@testable import OverlayUI
@testable import PolypointerApp

/// Acting, asking, reading and stopping.
@MainActor
@Suite struct ActionTests {
    @Test(arguments: [(PromptChoice.approve, "done"), (.deny, "denied")])
    func aRiskyActionWaitsForThePerson(_ choice: PromptChoice, _ outcome: String) async throws {
        let backend = FakeBackend()
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [FakeReader()]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        async let receipt = agent.click().outcome
        guard case .action(let request) = try await app.answer(choice) else {
            Issue.record("another prompt was shown")
            return
        }
        #expect(request.window == Desk.first)
        #expect(request.label == "Delete")
        #expect(try await receipt == outcome)
        #expect(backend.performed == (choice == .approve ? [Desk.first] : []))
        await app.stop()
    }

    @Test func theWindowThePersonTypesInIsLeftAlone() async throws {
        let backend = FakeBackend()
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [FakeReader(label: "Search")]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.person)
        try await eventually("the focus is known") {
            try await agent.click().reason == "would_divert_human_input"
        }
        #expect(backend.performed.isEmpty)
        await app.stop()
    }

    /// Without a driver: true answers, and nothing pretends to act.
    @Test func withoutDriversTheAppRunsAndSaysWhatItCannotDo() async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        #expect(try await agent.click().reason == "no_backend")
        // Declared risky by the agent, it would need the person, who is not asked for nothing.
        #expect(try await agent.call("click", ["target": ["element": "e1"], "risky": true])["reason"] as? String == "no_backend")
        #expect(app.surface.current == nil)
        #expect(try await agent.call("observe")["error"] as? String == "no_elements")
        let condition = ["kind": "text_present", "text": "x"]
        #expect(try await agent.call("wait_for", ["condition": condition])["error"] as? String == "no_elements")
        #expect(app.overlay.menuItems[0].title == "Agents can only look")
        #expect(Drivers().backends.isEmpty)
        await app.stop()
    }

    @Test func aPictureWithoutThePermissionSaysSo() async throws {
        let app = try TestApp(drivers: Drivers(readers: [FakeReader()]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        let answer = try await agent.call("observe", ["include_image": true])
        #expect(answer["error"] as? String == "permission_missing")
        #expect(answer["elements"] == nil)
        #expect(try await agent.call("observe")["elements"] != nil)
        await app.stop()
    }

    @Test(arguments: [
        (.permissionMissing, .permissionMissing), (.leaseLost, .windowGone), (.notOnScreen, .windowNotVisible),
        (.borderEmpty, .notCapturable), (.usedUp, .picturesUsedUp), (.geometryUncertain, .notReadable), (.busy, .notReadable), (.overloaded, .notReadable),
        (.deadline, .notReadable), (.cancelled, .notReadable), (.unavailable, .notReadable),
    ] as [(CaptureError, PerceptionError)])
    func everyFailedCaptureHasItsAnswer(_ error: CaptureError, _ answer: PerceptionError) {
        #expect(PerceptionError(error) == answer)
    }

    @Test func whatADriverDoesNotKnowCountsAsRisky() throws {
        let target = RiskTarget(TargetFacts(identity: "x", role: "button"))
        #expect(target.roleOrigin == .page)
        #expect(target.clickHandlers == .unknown)
        #expect(!target.takesInsertedText)
        #expect(target.surroundings == .unknown && target.inItem == .unknown)
        #expect(RiskTarget(TargetFacts(identity: "x", role: "button", inItem: true)).inItem == .yes)
        #expect(RiskTarget(TargetFacts(identity: "x", role: "button", inItem: false)).inItem == .no)
        #expect(target.isSecure && target.isDefaultButton && target.submitsForm)
        #expect(target.form == RiskTarget.Form(posts: true, asksPassword: true, asksPayment: true, defaultButtonLabel: nil))

        let partly = RiskTarget(TargetFacts(
            identity: "x", role: "button", form: .known(posts: false, asksPassword: nil, asksPayment: nil, defaultButtonLabel: "Go")
        ))
        #expect(partly.form == RiskTarget.Form(posts: false, asksPassword: true, asksPayment: true, defaultButtonLabel: "Go"))
        #expect(RiskTarget(TargetFacts(identity: "x", role: "button", form: .none)).form == nil)
        let search = TargetFacts.Form.known(posts: false, asksPassword: false, asksPayment: false, defaultButtonLabel: nil, opensAddress: true)
        #expect(RiskTarget(TargetFacts(identity: "x", role: "button", form: search)).form?.opensAddress == true)
        #expect(target.form?.opensAddress == false)
        #expect(RiskTarget(TargetFacts(identity: "x", role: "textfield", mayBeSecret: true)).mayBeSecret)
        #expect(!target.mayBeSecret)
        #expect(RiskTarget(TargetFacts(identity: "x", role: "button", unproven: .otherFocus)).unproven == .otherFocus)
        #expect(target.unproven == nil)
        let card = RiskTarget(TargetFacts(identity: "x", role: "button", alsoActs: [TargetFacts(identity: "y", role: "link")]))
        #expect(card.alsoActs == [RiskTarget(TargetFacts(identity: "y", role: "link"))])
        #expect(target.alsoActs == nil)
    }

    /// As the instructions for agents say: here observing again and repeating the action helps.
    @Test func afterAVoidApprovalARepeatedActionAsksAboutWhatIsThereNow() async throws {
        let backend = FakeBackend(), row = Shared(Surroundings(["Invoice"]))
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [FakeReader(surroundings: row)]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        async let void = agent.click()
        try await eventually("the person is asked") { app.surface.current != nil }
        row.set(Surroundings(["Photos"]))
        _ = try await app.answer(.approve)
        #expect(try await void.reason == "approval_void")
        #expect(backend.performed.isEmpty)

        async let repeated = agent.click()
        guard case .action(let request) = try await app.answer(.approve) else {
            Issue.record("another prompt was shown")
            return
        }
        #expect(request.surroundings == Surroundings(["Photos"]))
        #expect(request.textsChangedAfterApproval)
        #expect(try await repeated.outcome == "done")
        await app.stop()
    }

    /// And here it does not.
    @Test func withUnreadableSurroundingsNobodyIsAskedHoweverOftenTheAgentTries() async throws {
        let backend = FakeBackend()
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [FakeReader(surroundings: Shared(.unknown))]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        for _ in 0..<2 { #expect(try await agent.click().reason == "surroundings_unknown") }
        #expect(app.surface.current == nil)
        #expect(backend.performed.isEmpty)
        await app.stop()
    }

    @Test(arguments: [(.indistinct, "indistinct_element"), (.obstructed, "other_control"), (.tooLarge, "window_too_large"),
                      (.ambiguousWindow, "ambiguous_window"), (.tabNotSelected, "tab_not_selected"), (.tabBar, "tab_bar"), (.unknown, "stale_element")] as [(TargetAnswer, String)])
    func anElementThatCannotBePressedIsRefusedWithItsOwnAnswer(_ answer: TargetAnswer, _ reason: String) async throws {
        let backend = FakeBackend()
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader(answer: answer)]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        #expect(try await agent.click().reason == reason)
        #expect(app.surface.current == nil)
        #expect(backend.performed.isEmpty)
        await app.stop()
    }

    /// What a driver has to know about a button in a native app before its known name is enough.
    enum Fact: CaseIterable {
        case webContent, password, defaultButton, listItem, place

        /// `isKnown` false stands for a driver that cannot tell; else the fact speaks against the button.
        func spoil(_ facts: inout TargetFacts, isKnown: Bool) {
            switch self {
            case .webContent: facts.setForm(isInWebContent: isKnown ? true : nil, asksPassword: false, defaultButtonLabel: nil)
            case .password: facts.setForm(isInWebContent: false, asksPassword: isKnown ? true : nil, defaultButtonLabel: nil)
            case .defaultButton: facts.isDefaultButton = isKnown ? true : nil
            case .listItem: facts.inItem = isKnown ? true : nil
            case .place: facts.inDialogOrBar = isKnown ? false : nil
            }
        }
    }

    private static func saveButton(defaultButton: String? = nil) -> TargetFacts {
        var facts = TargetFacts(
            identity: "x", role: "AXButton", label: "Save", visibleText: "", inItem: false, inDialogOrBar: true, isDefaultButton: false
        )
        facts.setForm(isInWebContent: false, asksPassword: false, defaultButtonLabel: defaultButton)
        return facts
    }

    /// Accessibility presses the target itself; only in web content can the press go on to something else.
    @Test(arguments: [false, true, nil])
    func pressThroughAccessibilityReachesOnlyItsTargetOutsideOfWebContent(isInWebContent: Bool?) async throws {
        var facts = Self.saveButton()
        facts.setForm(isInWebContent: isInWebContent, asksPassword: false, defaultButtonLabel: nil)
        #expect(facts.alsoActs?.isEmpty == (isInWebContent == false ? true : nil))
        let click = Intent.click(.element(ElementRef(token: "x")))
        #expect(try await Self.rate(click, facts).refusal == (isInWebContent == false ? nil : .otherControl))
    }

    private static func rate(_ intent: Intent, _ facts: TargetFacts) async throws -> RiskAssessment {
        let classifier = TargetClassifier(drivers: Drivers(readers: [HarmlessReader(answer: .known(facts))]))
        let context = OfferContext(seat: try await TestApp().host.engine.openSeat(), window: Desk.first, proximity: .otherApp)
        return await classifier.classify(intent, context: context)
    }

    @Test(arguments: Fact.allCases, [true, false])
    func aKnownNameAsksWhenOneFactIsMissingOrSpeaksAgainstIt(_ fact: Fact, _ isKnown: Bool) async throws {
        let click = Intent.click(.element(ElementRef(token: "x")))
        #expect(try await Self.rate(click, Self.saveButton()).level == .safe)
        var facts = Self.saveButton()
        fact.spoil(&facts, isKnown: isKnown)
        #expect(try await Self.rate(click, facts).level > .safe)
    }

    @Test func thePromptForReturnNamesTheDefaultButtonOfANativeDialog() async throws {
        let facts = Self.saveButton(defaultButton: "Send")
        #expect(try await Self.rate(.click(.element(ElementRef(token: "x"))), facts).level == .safe)
        let press = try await Self.rate(.pressKey(KeyPress(key: "return")), facts)
        #expect(press.level > .safe && press.label?.hasSuffix("Send") == true)
    }

    /// As the instructions for agents say: here closing what is in the way helps.
    @Test func onceNothingCoversTheTargetTheRepeatedClickIsPerformed() async throws {
        struct CoveredReader: WindowReader {
            let isCovered: Shared<Bool>
            func reads(_ window: WindowRef) -> Bool { true }
            func elements(of window: WindowRef) async throws(PerceptionError) -> (all: [ObservedElement], blockedBy: WindowBlocker?) { ([], nil) }
            func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation { Observation("holds") }
            func facts(about target: Target?, in window: WindowRef) async -> TargetAnswer {
                isCovered.value ? .obstructed : await HarmlessReader().facts(about: target, in: window)
            }
        }
        let backend = FakeBackend(), isCovered = Shared(true)
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [CoveredReader(isCovered: isCovered)]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        #expect(try await agent.click().reason == "other_control")
        #expect(backend.performed.isEmpty)
        isCovered.set(false)
        #expect(try await agent.click().outcome == "done")
        await app.stop()
    }

    /// Reading a window through accessibility takes thousands of calls into its app.
    @Test func theDriverIsAskedOnceForEachRatingAndPointingAtSeveralControlsIsAllowed() async throws {
        let reader = HarmlessReader(answer: .obstructed), classifier = TargetClassifier(drivers: Drivers(readers: [reader]))
        let context = OfferContext(seat: try await TestApp().host.engine.openSeat(), window: Desk.first, proximity: .otherApp)
        let place = Target.point(WindowPoint(x: 1, y: 1))
        #expect(await classifier.classify(.hover(place), context: context).refusal == nil)
        #expect(reader.asked.value == 1)
        #expect(await classifier.classify(.click(place), context: context).refusal == .otherControl)
        #expect(reader.asked.value == 2)
    }

    /// What wakes by itself costs battery, so an app that waits has no limit and no display link running.
    @Test func anAppThatWaitsHasNoTimerAndNoDisplayLink() async throws {
        let app = try TestApp(drivers: Drivers(backends: [FakeBackend()], readers: [HarmlessReader()]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("a click works") { try await agent.click().outcome == "done" }
        try await eventually("nothing runs") {
            app.clock.isIdle && app.overlay.activity == OverlayActivity(displayLinks: 0, timers: 0)
        }
        withExtendedLifetime(agent) {}
        await app.stop()
    }

    /// The default policy allows no disturbance at all.
    @Test(arguments: [true, false]) func theGuardPolicyOfTheDriversDecides(_ allows: Bool) async throws {
        struct Allowing: GuardPolicy {
            func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? { .verifyOnly }
        }
        let backend = FakeBackend(disturbances: [.activation])
        var drivers = Drivers(backends: [backend], readers: [HarmlessReader()])
        if allows { drivers.guardPolicy = Allowing() }
        let app = try TestApp(drivers: drivers)
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        #expect(try await agent.click().outcome == (allows ? "done" : "refused"))
        await app.stop()
    }

    /// With the lease the same call gets as far as the missing permission.
    @Test func aPictureIsTakenOnlyOfALeasedWindow() async throws {
        let app = try TestApp(drivers: Drivers(readers: [FakeReader()]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        #expect(await app.pictureError(of: Desk.first) == .permissionMissing)
        #expect(await app.pictureError(of: Desk.second) == .windowGone)
        withExtendedLifetime(agent) {}
        await app.stop()
    }

    /// While input is released the engine is already stopped and the overlay is still there.
    @Test func theEngineStopsBeforeTheOverlayGoes() async throws {
        let seen = Mutex<[(isStopped: Bool, hasOverlay: Bool)]>([])
        struct Look { var ask: (@Sendable () async -> (Bool, Bool))? }
        let look = Mutex(Look())
        let backend = FakeBackend(onRelease: {
            if let state = await look.withLock({ $0 }).ask?() { seen.withLock { $0.append(state) } }
        })
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [FakeReader()]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        look.withLock { $0.ask = { [host = app.host, registrar = app.registrar] in (await host.snapshot().isStopped, await registrar.isRegistered) } }
        await app.stop()
        #expect(!seen.withLock { $0 }.isEmpty)
        #expect(seen.withLock { $0 }.allSatisfy { $0.isStopped && $0.hasOverlay })
        #expect(!app.registrar.isRegistered)
        withExtendedLifetime(agent) {}
    }
}
