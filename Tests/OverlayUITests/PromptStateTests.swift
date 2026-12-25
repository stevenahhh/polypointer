import Testing
@testable import OverlayUI

/// What the prompt on screen knows about itself and about the requests behind it.
@MainActor
struct PromptStateTests {
    let prompt = PromptHarness()

    private func answer(_ task: Task<PromptAnswer, Never>) async throws -> PromptAnswer { try await within { await task.value } }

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
        #expect(prompt.surface.state.refusedClicks == 1)
        prompt.click(.approve, input: prompt.hardware.postedClick())
        #expect(prompt.surface.state.refusedClicks == 2)
        prompt.click(.approve)
        #expect(try await answer(task) == .approved)
    }

    @Test func aRequestRightAfterAnAnswerIsNotTakenForTheSamePrompt() async throws {
        let first = try await prompt.ask()
        prompt.settle()
        prompt.click(.approve)
        #expect(try await answer(first) == .approved)
        let second = try await prompt.ask()
        #expect(!prompt.surface.isVisible && prompt.surface.history.count == 1)
        try await prompt.pause()
        #expect(prompt.surface.isVisible && prompt.surface.history.count == 2)
        prompt.center.cancelAll()
        #expect(try await answer(second) == .unanswered)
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
}
