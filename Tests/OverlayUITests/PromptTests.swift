import AppKit
import SeatCore
import SeatEngine
import Testing
@testable import OverlayUI

@MainActor
struct PromptTests {
    let prompt = PromptHarness()

    func answer(_ task: Task<PromptAnswer, Never>) async throws -> PromptAnswer { try await within { await task.value } }

    @Test(arguments: [(PromptChoice.approve, PromptAnswer.approved), (.deny, .denied)])
    func aHardwareClickAnswers(choice: PromptChoice, expected: PromptAnswer) async throws {
        let task = try await prompt.ask()
        prompt.settle()
        prompt.click(choice)
        #expect(try await answer(task) == expected)
        #expect(!prompt.surface.isVisible)
        try await prompt.timersEnd()
        #expect(prompt.center.timers.isEmpty)
    }

    @Test(arguments: [PromptChoice.approve, .deny])
    func syntheticAndForgedClicksLeaveThePromptOpen(choice: PromptChoice) async throws {
        let task = try await prompt.ask()
        prompt.settle()
        prompt.click(choice, input: prompt.hardware.postedClick())
        prompt.click(choice, input: prompt.hardware.forgedClick())
        #expect(prompt.surface.isVisible)
        #expect(prompt.center.openRequests == 1)
        prompt.clock.advance(by: .seconds(60))
        #expect(try await answer(task) == .unanswered)
    }

    @Test func bothHalvesOfTheClickMustBeHardware() async throws {
        let task = try await prompt.ask()
        prompt.settle()
        let id = prompt.surface.current
        prompt.center.mouseDown(.approve, prompt: id, input: prompt.hardware.click())
        prompt.center.mouseUp(.approve, prompt: id, input: prompt.hardware.postedClick())
        prompt.center.mouseDown(.approve, prompt: id, input: prompt.hardware.postedClick())
        prompt.center.mouseUp(.approve, prompt: id, input: prompt.hardware.click())
        #expect(prompt.surface.isVisible)
        prompt.center.cancelAll()
        #expect(try await answer(task) == .unanswered)
    }

    @Test func releasingElsewhereAnswersNothing() async throws {
        let task = try await prompt.ask()
        prompt.settle()
        let id = prompt.surface.current
        for released in [nil, PromptChoice.approve] {
            prompt.center.mouseDown(.deny, prompt: id, input: prompt.hardware.click())
            prompt.center.mouseUp(released, prompt: id, input: prompt.hardware.click())
        }
        #expect(prompt.surface.isVisible)
        prompt.center.cancelAll()
        #expect(try await answer(task) == .unanswered)
    }

    @Test func aClickAimedAtWhatWasThereBeforeIsIgnored() async throws {
        let queuedBefore = prompt.hardware.click()
        let task = try await prompt.ask()
        prompt.hardware.pass(0.4)
        prompt.click(.approve)
        prompt.hardware.pass(5)
        prompt.click(.approve, input: queuedBefore)
        #expect(prompt.surface.isVisible)
        prompt.click(.approve)
        #expect(try await answer(task) == .approved)
    }

    @Test func aCancelledRequestDisappearsAndDenies() async throws {
        let task = Task { await prompt.center.ask(Fixture.request) }
        try await prompt.surface.shown.wait()
        task.cancel()
        #expect(try await within { await task.value } == .denied)
        #expect(!prompt.surface.isVisible)
        #expect(prompt.center.openRequests == 0)
    }

    @Test func aRequestCancelledBeforeItStartsIsNeverShown() async throws {
        let task = Task { await prompt.center.ask(Fixture.request) }
        task.cancel()
        #expect(try await within { await task.value } == .denied)
        #expect(prompt.surface.history.isEmpty)
    }

    @Test func aClickThatArrivesAfterCancellationApprovesNothing() async throws {
        let task = try await prompt.ask()
        prompt.settle()
        // The cancellation still waits for the main actor when the click is handled.
        task.cancel()
        prompt.click(.approve)
        #expect(try await answer(task) == .unanswered)
    }

    @Test func aClickBegunOnAClosedPromptCannotAnswerTheNextOne() async throws {
        let first = try await prompt.ask()
        let second = try await prompt.ask(.action(Fixture.request(label: "Delete", slot: 1)))
        prompt.settle()
        let firstID = prompt.surface.current
        prompt.center.mouseDown(.approve, prompt: firstID, input: prompt.hardware.click())
        first.cancel()
        #expect(try await answer(first) == .unanswered)
        let secondID = prompt.surface.current
        #expect(secondID != firstID)
        prompt.settle()
        prompt.center.mouseUp(.approve, prompt: secondID, input: prompt.hardware.click())
        prompt.center.mouseUp(.approve, prompt: firstID, input: prompt.hardware.click())
        prompt.click(.approve, prompt: firstID)
        #expect(prompt.center.openRequests == 1)
        prompt.click(.deny)
        #expect(try await answer(second) == .denied)
    }

    @Test func aTimeoutDeniesAndShowsTheNextRequest() async throws {
        let first = try await prompt.ask()
        prompt.clock.advance(by: .seconds(30))
        let second = try await prompt.ask(.action(Fixture.request(label: "Delete", slot: 1)))
        prompt.clock.advance(by: .seconds(30))
        #expect(try await answer(first) == .unanswered)
        #expect(prompt.surface.history.map(\.subject) == [.action(Fixture.request), .action(Fixture.request(label: "Delete", slot: 1))])
        prompt.settle()
        prompt.click(.approve)
        #expect(try await answer(second) == .approved)
    }

    @Test func theQueueIsLimitedPerKindAndSeatsComeBeforeConnectingApps() async throws {
        let app = PromptSubject.newApp(ConnectingApp(name: "Tool", bundleIdentifier: nil, path: nil))
        var tasks: [Task<PromptAnswer, Never>] = []
        for _ in 0..<4 { tasks.append(try await prompt.ask(app)) }
        #expect(try await within { await prompt.center.answer(app) } == .unanswered)
        for slot in 0..<4 { tasks.append(try await prompt.ask(.action(Fixture.request(label: "Send", slot: slot)))) }
        #expect(try await within { await prompt.center.ask(Fixture.request) } == .denied)

        prompt.settle()
        prompt.click(.deny)
        #expect(try await answer(tasks[0]) == .denied)
        #expect(prompt.surface.history.last?.subject == .action(Fixture.request))
        prompt.center.cancelAll()
        for task in tasks.dropFirst() { #expect(try await answer(task) == .unanswered) }
    }

    @Test func aClickDatedInTheFutureDoesNotShortenTheSettleTime() async throws {
        let task = try await prompt.ask()
        prompt.hardware.pass(0.4)
        var early = prompt.hardware.click()
        early.timestamp += 0.2
        prompt.click(.approve, input: early)
        #expect(prompt.surface.isVisible)
        prompt.center.cancelAll()
        #expect(try await answer(task) == .unanswered)
    }

    @Test func theTimeoutCountsFromTheMomentAPromptIsShown() async throws {
        let app = PromptSubject.newApp(ConnectingApp(name: "Tool", bundleIdentifier: nil, path: nil))
        let first = try await prompt.ask(app)
        let second = try await prompt.ask(app)
        #expect(prompt.center.timers.count == 1)
        prompt.clock.advance(by: .seconds(60))
        #expect(try await answer(first) == .unanswered)
        prompt.clock.advance(by: .seconds(59))
        prompt.settle()
        prompt.click(.approve)
        #expect(try await answer(second) == .approved)
    }

    @Test func aRequestTheEngineWillNotWaitForIsNeverShown() async throws {
        let first = try await prompt.ask(.newApp(ConnectingApp(name: "Tool", bundleIdentifier: nil, path: nil)))
        let late = try await prompt.ask()
        prompt.clock.advance(by: .seconds(57))
        prompt.settle()
        prompt.click(.deny)
        #expect(try await answer(first) == .denied)
        #expect(try await answer(late) == .unanswered)
        #expect(prompt.surface.history.count == 1)
        #expect(!prompt.surface.isVisible)
    }

    @Test func aWaitingRequestEndsWhenTheEngineStopsWaiting() async throws {
        let first = try await prompt.ask(.newApp(ConnectingApp(name: "Tool", bundleIdentifier: nil, path: nil)))
        let waiting = try await prompt.ask()
        prompt.clock.advance(by: .seconds(30))
        prompt.settle()
        prompt.click(.deny)
        #expect(try await answer(first) == .denied)
        #expect(prompt.surface.isVisible)
        prompt.clock.advance(by: .seconds(30))
        #expect(try await answer(waiting) == .unanswered)
    }

    @Test func aClosedCenterShowsNothing() async throws {
        let open = try await prompt.ask()
        prompt.center.close()
        #expect(try await answer(open) == .unanswered)
        #expect(try await within { await prompt.center.ask(Fixture.request) } == .denied)
        #expect(prompt.surface.history.count == 1)
    }

    @Test func cancellingAllShowsNoOtherPromptInBetween() async throws {
        var tasks: [Task<PromptAnswer, Never>] = []
        for slot in 0..<3 { tasks.append(try await prompt.ask(.action(Fixture.request(label: "Send", slot: slot)))) }
        prompt.center.cancelAll()
        #expect(prompt.surface.history.count == 1)
        #expect(!prompt.surface.isVisible)
        for task in tasks { #expect(try await answer(task) == .unanswered) }
    }
}

private struct PromptGate: ConfirmationGate {
    let prompt: any ConfirmationPrompt
    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer { await prompt.ask(request) }
}

private struct RiskyButton: RiskClassifier {
    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        RiskAssessment(level: .risky, label: "Send", identity: "send-button")
    }
}

private struct NoFocus: HumanFocusSource { let humanKeyWindow: SeatCore.WindowRef? = nil }

private struct WorkingBackend: InputBackend {
    let kind = BackendKind.cdp
    let performed = Counter()

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }
    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        try permit.authorize()
        performed.add()
        return Delivery(proof: .verified(Observation("clicked")), guardReport: .clean)
    }
    func releaseAll(seat: SeatID) async {}
}

/// The prompt behind the real engine.
@MainActor
struct PromptWithEngineTests {
    let prompt = PromptHarness()
    private let backend = WorkingBackend()

    private func start() async throws -> (SeatHost, Task<ActionReceipt, Never>) {
        let host = SeatHost(
            backends: [backend], humanFocus: NoFocus(), denyList: try .bundled(), clock: prompt.clock,
            classifier: RiskyButton(), gate: PromptGate(prompt: prompt.center)
        )
        let seat = try await host.engine.openSeat()
        try await host.engine.lease(LeaseCandidate(window: Fixture.window, bundleIdentifier: "com.example.editor"), for: seat)
        let action = Task { await host.engine.perform(.click(.point(WindowPoint(x: 1, y: 1))), seat: seat) }
        try await prompt.surface.shown.wait()
        prompt.settle()
        return (host, action)
    }

    @Test func aHardwareApprovalLetsTheActionRun() async throws {
        let (_, action) = try await start()
        prompt.click(.approve, input: prompt.hardware.postedClick())
        #expect(backend.performed.count == 0)
        prompt.click(.approve)
        #expect(try await within { await action.value }.outcome == .done(Observation("clicked")))
        #expect(backend.performed.count == 1)
    }

    @Test func stopDuringAPromptEndsTheActionAndThePrompt() async throws {
        let (host, action) = try await start()
        try await within { await host.stopAll() }
        prompt.click(.approve)
        #expect(try await within { await action.value }.outcome == .stopped(.humanStop, eventsPosted: 0))
        #expect(backend.performed.count == 0)
    }
}

struct HardwareInputTests {
    let hardware = FakeHardware()

    @Test func onlyEventsWithADeviceOriginAndDeviceActivityAreAccepted() {
        let real = hardware.click()
        #expect(hardware.policy.accepts(real, .down))
        var changed = real
        changed.sourcePID = 4242
        #expect(!hardware.policy.accepts(changed, .down))
        changed = real
        changed.sourcePID = nil
        #expect(!hardware.policy.accepts(changed, .down))
        changed = real
        changed.sourceStateID = -1
        #expect(!hardware.policy.accepts(changed, .down))
        changed = real
        changed.sourceStateID = 77
        #expect(!hardware.policy.accepts(changed, .down))
        changed = real
        changed.userData = 1
        #expect(!hardware.policy.accepts(changed, .down))
        changed = real
        changed.timestamp += 5
        #expect(!hardware.policy.accepts(changed, .down))
    }

    @Test func forgedFieldsFailWhenTheHardwareStateSawNoClickThen() {
        #expect(!hardware.policy.accepts(hardware.forgedClick(), .down))
        _ = hardware.click()
        hardware.pass(1)
        #expect(!hardware.policy.accepts(hardware.forgedClick(), .down))
    }

    @Test func eachHalfNeedsItsOwnSignal() {
        var policy = hardware.policy
        let click = hardware.click()
        policy.timeSince = { $0 == .down ? 0 : 100 }
        #expect(policy.accepts(click, .down))
        #expect(!policy.accepts(click, .up))
    }

    @Test(arguments: [nil, -1, .nan, .infinity] as [TimeInterval?])
    func aMissingOrImpossibleSignalRefuses(age: TimeInterval?) {
        var policy = hardware.policy
        policy.timeSince = { _ in age }
        #expect(!policy.accepts(hardware.click(), .down))
    }

    @Test func aSignalFromAnotherClickRefuses() {
        let forged = hardware.forgedClick()
        hardware.pass(1)
        _ = hardware.click()
        #expect(!hardware.policy.accepts(forged, .down))
    }

    @Test func aRealClickHandledLateIsStillAccepted() {
        let click = hardware.click()
        hardware.pass(3)
        #expect(hardware.policy.accepts(click, .down))
    }

    @Test(arguments: [ClickHalf.down, .up])
    func theSystemGivesTheSignalWithoutAnyPermission(half: ClickHalf) throws {
        #expect(try #require(HardwareInputPolicy().timeSince(half)) >= 0)
    }

    /// The events are created but never posted.
    @Test @MainActor func originFieldsAreReadFromTheEvent() throws {
        let origin = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left))
        origin.setIntegerValueField(.eventSourceUnixProcessID, value: 4242)
        origin.setIntegerValueField(.eventSourceUserData, value: 7)
        let facts = InputFacts(try #require(NSEvent(cgEvent: origin)))
        #expect(facts.sourcePID == 4242)
        #expect(facts.userData == 7)
    }
}

@MainActor
struct PromptButtonTests {
    @Test func onlyMouseEventsReachTheHandlers() throws {
        var downs = 0
        var ups: [Bool] = []
        let button = ClickOnlyButton(title: "Allow", help: "Click", onDown: { _ in downs += 1 }, onUp: { inside, _ in ups.append(inside) })
        button.frame = CGRect(x: 0, y: 0, width: 100, height: 30)
        let returnKey = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        button.performClick(nil)
        button.cell?.performClick(nil)
        _ = button.accessibilityPerformPress()
        #expect(button.action == nil)
        #expect(!button.performKeyEquivalent(with: returnKey))
        #expect(!button.acceptsFirstResponder)
        #expect(button.acceptsFirstMouse(for: nil))
        #expect(button.keyEquivalent.isEmpty)
        #expect(downs == 0 && ups.isEmpty)

        func mouse(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: 10), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        button.mouseDown(with: try mouse(.leftMouseDown, 10))
        button.mouseUp(with: try mouse(.leftMouseUp, 10))
        button.mouseUp(with: try mouse(.leftMouseUp, 500))
        #expect(downs == 1)
        #expect(ups == [true, false])
    }

    @Test func overlayPanelsNeverTakeFocusAndStayVisible() {
        let cursor = CursorPanel(style: CursorStyle(slot: 0, name: "Agent 1"), label: "Cursor of Agent 1").panel
        let prompt = PromptPanel(names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"]))).panel
        for panel in [cursor, prompt] {
            #expect(!panel.canBecomeKey)
            #expect(!panel.canBecomeMain)
            #expect(!panel.hidesOnDeactivate)
            #expect(panel.styleMask.contains(.nonactivatingPanel))
            #expect(!panel.isVisible)
        }
        #expect(cursor.ignoresMouseEvents)
        #expect(!prompt.ignoresMouseEvents)
        #expect(prompt.level > cursor.level)
    }
}
