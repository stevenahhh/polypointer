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
        #expect(app.menuTitles.contains("Agents can only look"))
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
        (.borderEmpty, .notCapturable), (.geometryUncertain, .notReadable), (.busy, .notReadable), (.overloaded, .notReadable),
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

    @Test(arguments: [(.indistinct, "indistinct_element"), (.obstructed, "other_control"), (.unknown, "stale_element")] as [(TargetAnswer, String)])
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

    /// Nil for the web content: the path from the window to the target was not read completely.
    @Test(arguments: [
        (false, false, nil, true), (false, false, "Send", true), (nil, false, nil, false), (true, false, nil, false),
        (false, true, nil, false), (false, nil, nil, false),
    ] as [(Bool?, Bool?, String?, Bool)])
    func aKnownNameInANativeAppAsksOnlyBesideAPassword(
        _ isInWebContent: Bool?, _ asksPassword: Bool?, _ defaultButton: String?, _ isSafe: Bool
    ) async throws {
        var facts = TargetFacts(identity: "x", role: "AXButton", label: "Search", inItem: false, isDefaultButton: false)
        facts.setForm(isInWebContent: isInWebContent, asksPassword: asksPassword, defaultButtonLabel: defaultButton)
        let classifier = TargetClassifier(drivers: Drivers(readers: [HarmlessReader(answer: .known(facts))]))
        let context = OfferContext(seat: try await TestApp().host.engine.openSeat(), window: Desk.first, proximity: .otherApp)
        let click = await classifier.classify(.click(.element(ElementRef(token: "x"))), context: context)
        #expect((click.level == .safe) == isSafe)
        guard let defaultButton else { return }
        let press = await classifier.classify(.pressKey(KeyPress(key: "return")), context: context)
        #expect(press.level > .safe && press.label?.hasSuffix(defaultButton) == true)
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
