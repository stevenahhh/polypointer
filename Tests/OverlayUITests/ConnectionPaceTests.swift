import SeatCore
import Testing
@testable import OverlayUI

private let team = ProgramSigner.team(identifier: "com.example.tool", team: "ABCDE12345")

struct ConnectionPaceTests {
    private func at(_ seconds: Int) -> Moment { Moment(sinceOrigin: .seconds(seconds)) }

    private func apple(_ index: Int) -> ProgramSigner { .apple(identifier: "com.apple.tool\(index)") }

    @Test func theSameProgramWaitsTwiceAsLongEachTimeUpToAnHour() {
        var pace = ConnectionPace()
        var now = 0
        for pause in [60, 120, 240, 480, 960, 1920, 3600, 3600] {
            pace.wentUnanswered(team, at: at(now))
            #expect(!pace.allows(team, at: at(now + pause - 1)))
            now += max(pause, 300)
            #expect(pace.allows(team, at: at(now)))
        }
    }

    @Test func aNewIdentityOfTheSameSourceDoesNotHelp() {
        var pace = ConnectionPace()
        pace.wentUnanswered(.unproven, at: at(0))
        pace.wentUnanswered(team, at: at(0))
        #expect(!pace.allows(.unproven, at: at(59)))
        #expect(!pace.allows(.team(identifier: "com.example.renamed", team: "ABCDE12345"), at: at(59)))
        #expect(pace.allows(.team(identifier: "com.example.tool", team: "OTHERTEAM1"), at: at(59)))
        #expect(pace.allows(apple(0), at: at(59)))
    }

    @Test func afterFourInARowAllProgramsShareOneQuestionInFiveMinutes() {
        var pace = ConnectionPace()
        for index in 0..<4 {
            #expect(pace.allows(apple(9), at: at(index)))
            pace.wentUnanswered(apple(index), at: at(index))
        }
        #expect(!pace.allows(apple(9), at: at(3 + 299)))
        #expect(pace.allows(apple(9), at: at(3 + 300)))
        pace.wentUnanswered(apple(9), at: at(303))
        #expect(!pace.allows(apple(8), at: at(303 + 299)))
    }

    @Test func anAnswerEndsTheSharedPauseAndThatOfTheProgram() {
        var pace = ConnectionPace()
        for index in 0..<4 { pace.wentUnanswered(apple(index), at: at(0)) }
        pace.wasAnswered(apple(0))
        #expect(pace.allows(apple(0), at: at(1)))
        #expect(pace.allows(apple(9), at: at(1)))
        #expect(!pace.allows(apple(1), at: at(1)))
        pace.wentUnanswered(apple(0), at: at(1))
        #expect(pace.allows(apple(0), at: at(61)))
        #expect(pace.allows(apple(9), at: at(2)))
    }

    @Test func aLongQuietProgramStartsAgain() {
        var pace = ConnectionPace()
        pace.wentUnanswered(team, at: at(0))
        pace.wentUnanswered(team, at: at(60 + 3600))
        #expect(pace.allows(team, at: at(60 + 3600 + 60)))
    }
}

@MainActor
struct ConnectionPromptTests {
    let prompt = PromptHarness()

    private func ask(_ signer: ProgramSigner) async throws -> Task<PromptAnswer, Never> {
        try await prompt.ask(.newApp(Fixture.app(signer)))
    }

    private func answer(_ task: Task<PromptAnswer, Never>) async throws -> PromptAnswer { try await within { await task.value } }

    private func timesOut(_ signer: ProgramSigner) async throws {
        let task = try await ask(signer)
        prompt.clock.advance(by: .seconds(60))
        #expect(try await answer(task) == .unanswered)
    }

    /// Ends at once, without a prompt.
    private func isRefused(_ signer: ProgramSigner) async throws -> Bool {
        let shown = prompt.surface.history.count
        let answer = try await within { await prompt.center.askToConnect(Fixture.app(signer), within: .seconds(60)) }
        return answer == .unanswered && prompt.surface.history.count == shown
    }

    @Test func theCallerCanTellSilenceFromADenial() async throws {
        let denied = try await ask(team)
        prompt.settle()
        prompt.click(.deny)
        #expect(try await answer(denied) == .denied)
        try await timesOut(team)
    }

    @Test func aProgramThatKeepsConnectingIsNotShownAgainAtOnce() async throws {
        try await timesOut(.unproven)
        for _ in 0..<100 { #expect(try await isRefused(.unproven)) }
        #expect(prompt.surface.history.count == 1)
        prompt.clock.advance(by: .seconds(60))
        try await timesOut(.unproven)
        #expect(prompt.surface.history.count == 2)
    }

    /// Four changing programs fill the queue, but only the first is shown, so another program waits
    /// for one prompt and not for four.
    @Test func queuedQuestionsOfAPausedSourceAreDropped() async throws {
        var tasks: [Task<PromptAnswer, Never>] = []
        for _ in 0..<4 { tasks.append(try await ask(.unproven)) }
        prompt.clock.advance(by: .seconds(60))
        for task in tasks { #expect(try await answer(task) == .unanswered) }
        #expect(prompt.surface.history.count == 1)
        #expect(!prompt.surface.isVisible)
        try await timesOut(team)
    }

    @Test func aPausedProgramTakesNoPlaceInTheQueue() async throws {
        try await timesOut(.unproven)
        let open = try await ask(team)
        for _ in 0..<4 { #expect(try await isRefused(.unproven)) }
        #expect(prompt.center.openRequests == 1)
        prompt.center.cancelAll()
        #expect(try await answer(open) == .unanswered)
    }

    /// A program that gives up makes its prompt vanish, which is no better than letting it time out.
    @Test func givingUpCountsAsUnanswered() async throws {
        let task = try await ask(team)
        task.cancel()
        #expect(try await answer(task) == .unanswered)
        #expect(try await isRefused(team))
    }

    @Test func stoppingAllAgentsPausesNoProgram() async throws {
        let task = try await ask(team)
        prompt.center.cancelAll()
        #expect(try await answer(task) == .unanswered)
        try await timesOut(team)
    }

    @Test func aQuestionItsCallerWillNotWaitForIsNeverShown() async throws {
        let first = try await ask(team)
        let late = Task { await prompt.center.askToConnect(Fixture.app(.unproven), within: .seconds(60)) }
        try await within { while await prompt.center.openRequests < 2 { await Task.yield() } }
        prompt.clock.advance(by: .seconds(57))
        prompt.settle()
        prompt.click(.approve)
        #expect(try await answer(first) == .approved)
        #expect(try await answer(late) == .unanswered)
        #expect(prompt.surface.history.count == 1)
    }
}
