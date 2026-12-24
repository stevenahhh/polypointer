import SeatCore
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
        try await prompt.pause()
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
        #expect(!prompt.surface.isVisible)
        try await prompt.pause()
        #expect(prompt.surface.history.map(\.subject) == [.action(Fixture.request), .action(Fixture.request(label: "Delete", slot: 1))])
        prompt.settle()
        prompt.click(.approve)
        #expect(try await answer(second) == .approved)
    }

    @Test func theQueueIsLimitedPerKindAndSeatsComeBeforeConnectingApps() async throws {
        let app = PromptSubject.newApp(Fixture.app(.unproven))
        var tasks: [Task<PromptAnswer, Never>] = []
        for _ in 0..<4 { tasks.append(try await prompt.ask(app)) }
        #expect(try await within { await prompt.center.answer(app) } == .onHold)
        for slot in 0..<4 { tasks.append(try await prompt.ask(.action(Fixture.request(label: "Send", slot: slot)))) }
        #expect(try await within { await prompt.center.ask(Fixture.request) } == .denied)

        prompt.settle()
        prompt.click(.deny)
        #expect(try await answer(tasks[0]) == .denied)
        try await prompt.pause()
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
        let app = PromptSubject.newApp(Fixture.app(.unproven))
        let first = try await prompt.ask(app)
        let second = try await prompt.ask(.newApp(Fixture.app(.team(identifier: "com.example.other", team: "OTHERTEAM1"))))
        // Of the first one: its end, and the time in which no click counts.
        #expect(prompt.center.timers.count == 2)
        prompt.clock.advance(by: .seconds(60))
        #expect(try await answer(first) == .unanswered)
        try await prompt.pause()
        prompt.clock.advance(by: .seconds(59))
        prompt.settle()
        prompt.click(.approve)
        #expect(try await answer(second) == .approved)
    }

    @Test func aRequestTheEngineWillNotWaitForIsNeverShown() async throws {
        let first = try await prompt.ask(.newApp(Fixture.app(.unproven)))
        let late = try await prompt.ask()
        prompt.clock.advance(by: .seconds(57))
        prompt.settle()
        prompt.click(.deny)
        #expect(try await answer(first) == .denied)
        try await prompt.pause()
        #expect(try await answer(late) == .unanswered)
        #expect(prompt.surface.history.count == 1)
        #expect(!prompt.surface.isVisible)
    }

    @Test func aWaitingRequestEndsWhenTheEngineStopsWaiting() async throws {
        let first = try await prompt.ask(.newApp(Fixture.app(.unproven)))
        let waiting = try await prompt.ask()
        prompt.clock.advance(by: .seconds(30))
        prompt.settle()
        prompt.click(.deny)
        #expect(try await answer(first) == .denied)
        try await prompt.pause()
        #expect(prompt.surface.isVisible)
        prompt.clock.advance(by: .seconds(30))
        #expect(try await answer(waiting) == .unanswered)
    }

    private func isSettled(_ expected: Bool) async throws {
        try await within { [surface = prompt.surface] in while await surface.state.isSettled != expected { await Task.yield() } }
    }

    @Test func theSurfaceKnowsWhenAClickCounts() async throws {
        let task = try await prompt.ask()
        #expect(!prompt.surface.state.isSettled)
        prompt.clock.advance(by: .milliseconds(500))
        try await isSettled(true)
        prompt.center.promptMoved()
        #expect(!prompt.surface.state.isSettled)
        prompt.clock.advance(by: .milliseconds(500))
        try await isSettled(true)
        prompt.center.cancelAll()
        _ = try await answer(task)
    }

    @Test func onlyAWholeClickOnAReadyButtonIsSaidNotToCount() async throws {
        let task = try await prompt.ask()
        prompt.click(.approve, input: prompt.hardware.postedClick())
        #expect(!prompt.surface.state.isClickRefused)
        prompt.settle()
        let id = prompt.surface.current
        prompt.center.mouseDown(.approve, prompt: id, input: prompt.hardware.postedClick())
        prompt.center.mouseUp(nil, prompt: id, input: prompt.hardware.postedClick())
        #expect(!prompt.surface.state.isClickRefused)
        prompt.click(.approve, input: prompt.hardware.postedClick())
        #expect(prompt.surface.state.isClickRefused)
        prompt.click(.approve)
        #expect(try await answer(task) == .approved)
    }

    @Test func thePromptKnowsHowManyRequestsWait() async throws {
        var tasks = [try await prompt.ask()]
        #expect(prompt.surface.state.waiting == 0)
        for slot in 1..<3 { tasks.append(try await prompt.ask(.action(Fixture.request(label: "Send", slot: slot)))) }
        #expect(prompt.surface.state.waiting == 2)
        tasks[2].cancel()
        _ = try await answer(tasks[2])
        #expect(prompt.surface.state.waiting == 1)
        prompt.settle()
        prompt.click(.deny)
        #expect(!prompt.surface.isVisible)
        // A request that comes in the gap waits for its end too.
        tasks.append(try await prompt.ask(.action(Fixture.request(label: "Send", slot: 3))))
        #expect(!prompt.surface.isVisible)
        try await prompt.pause()
        #expect(prompt.surface.isVisible && prompt.surface.state.waiting == 1)
        prompt.center.cancelAll()
        for task in tasks { _ = try await answer(task) }
        try await prompt.timersEnd()
        #expect(prompt.center.timers.isEmpty)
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
