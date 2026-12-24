import Darwin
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
        #expect(Drivers.included.backends.isEmpty)
        await app.stop()
    }

    /// The capture asks about the lease before the permission, so this also shows that it gets a true answer.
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
        #expect(target.isSecure && target.isDefaultButton && target.submitsForm)
        #expect(target.form == RiskTarget.Form(posts: true, asksPassword: true, asksPayment: true, defaultButtonLabel: nil))

        let partly = RiskTarget(TargetFacts(
            identity: "x", role: "button", form: .known(posts: false, asksPassword: nil, asksPayment: nil, defaultButtonLabel: "Go")
        ))
        #expect(partly.form == RiskTarget.Form(posts: false, asksPassword: true, asksPayment: true, defaultButtonLabel: "Go"))
        #expect(RiskTarget(TargetFacts(identity: "x", role: "button", form: .none)).form == nil)
    }

    @Test func anElementThatNothingTellsApartIsRefusedWithItsOwnAnswer() async throws {
        let backend = FakeBackend()
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader(isIndistinct: true)]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        #expect(try await agent.click().reason == "indistinct_element")
        #expect(app.surface.current == nil)
        #expect(backend.performed.isEmpty)
        await app.stop()
    }

    /// The overlay denies open prompts at once; the engine alone would leave them on the screen.
    @Test func theTestHookStopsThroughTheOverlayAndNothingActsAfterwards() async throws {
        let backend = FakeBackend()
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [FakeReader()]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        async let receipt = agent.click().outcome
        try await eventually("the person is asked") { app.surface.current != nil }
        let promptsWhenStopped = Mutex<Bool?>(nil)
        let signals = AppDelegate.signals(stopAll: {
            app.composition.stopAll()
            promptsWhenStopped.withLock { $0 = app.surface.current != nil }
        }, quit: {})
        kill(getpid(), SIGUSR1)
        try await eventually("the stop arrived") { promptsWhenStopped.withLock { $0 } != nil }
        #expect(promptsWhenStopped.withLock { $0 } == false)
        #expect(["stopped", "denied"].contains(try await receipt))
        try await eventually("the engine stopped") { await app.host.snapshot().isStopped }
        #expect(try await agent.click().outcome == "stopped")
        #expect(backend.performed.isEmpty)
        for signal in signals { signal.cancel() }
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
