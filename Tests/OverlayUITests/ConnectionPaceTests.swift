import SeatCore
import Testing
@testable import OverlayUI

private let team = ProgramSigner.team(identifier: "com.example.tool", team: "ABCDE12345")

struct ConnectionPaceTests {
    private let tool = Fixture.app(team)

    private func at(_ seconds: Int) -> Moment { Moment(sinceOrigin: .seconds(seconds)) }

    private func apple(_ index: Int) -> ConnectingApp { Fixture.app(.apple(identifier: "com.apple.tool\(index)")) }

    @Test func theSameProgramWaitsTwiceAsLongEachTimeUpToAnHour() {
        var pace = ConnectionPace()
        var now = 0
        for pause in [60, 120, 240, 480, 960, 1920, 3600, 3600] {
            pace.ended(tool, approved: false, at: at(now))
            #expect(!pace.allows(tool, at: at(now + pause - 1)))
            now += max(pause, 300)
            #expect(pace.allows(tool, at: at(now)))
        }
    }

    @Test func aNewIdentityOfTheSameSourceDoesNotHelp() {
        var pace = ConnectionPace()
        pace.ended(Fixture.app(.unproven), approved: false, at: at(0))
        pace.ended(tool, approved: false, at: at(0))
        #expect(!pace.allows(Fixture.app(.unproven, name: "Other"), at: at(59)))
        #expect(!pace.allows(Fixture.app(.team(identifier: "com.example.renamed", team: "ABCDE12345")), at: at(59)))
        #expect(pace.allows(Fixture.app(.team(identifier: "com.example.tool", team: "OTHERTEAM1")), at: at(59)))
        #expect(pace.allows(apple(0), at: at(59)))
    }

    @Test func afterFourInARowAllProgramsShareOneQuestionInFiveMinutes() {
        var pace = ConnectionPace()
        for index in 0..<4 {
            #expect(pace.allows(apple(9), at: at(index)))
            pace.ended(apple(index), approved: false, at: at(index))
        }
        #expect(!pace.allows(apple(9), at: at(3 + 299)))
        #expect(pace.allows(apple(9), at: at(3 + 300)))
        pace.ended(apple(9), approved: false, at: at(303))
        #expect(!pace.allows(apple(8), at: at(303 + 299)))
    }

    @Test func anApprovalEndsOnlyThePauseOfItsProgram() {
        var pace = ConnectionPace()
        for index in 0..<4 { pace.ended(apple(index), approved: false, at: at(0)) }
        pace.ended(apple(0), approved: true, at: at(1))
        #expect(!pace.allows(apple(9), at: at(299)))
        #expect(pace.allows(apple(9), at: at(300)))
        pace.ended(apple(1), approved: false, at: at(300))
        #expect(!pace.allows(apple(1), at: at(300 + 119)))
        pace.ended(apple(0), approved: false, at: at(300))
        #expect(pace.allows(apple(0), at: at(360)))
        #expect(pace.allows(apple(9), at: at(301)))
    }

    @Test func aLongQuietProgramStartsAgain() {
        var pace = ConnectionPace()
        pace.ended(tool, approved: false, at: at(0))
        pace.ended(tool, approved: false, at: at(60 + 3600))
        #expect(pace.allows(tool, at: at(60 + 3600 + 60)))
    }

    /// Every program of these tests was refused once, and all of them share a pause.
    private func paused(_ apps: [ConnectingApp]) -> ConnectionPace {
        var pace = ConnectionPace()
        for app in apps { pace.ended(app, approved: false, at: at(0)) }
        return pace
    }

    private func heldApps(_ pace: ConnectionPace, at seconds: Int = 1) -> [ConnectingApp] {
        pace.heldBack(at: at(seconds), queueIsFull: false).map(\.app)
    }

    @Test func aChoiceBelongsToOneProgramAndIsUsedOnce() {
        var pace = paused((0..<4).map(apple))
        let mine = Fixture.app(.unproven, name: "My Script", path: "/Users/Shared/my-script")
        let others = [
            Fixture.app(.unproven, name: "My Script", path: "/tmp/my-script"),
            Fixture.app(.unproven, name: "Other", path: "/Users/Shared/my-script"),
            Fixture.app(team, name: "My Script", path: "/Users/Shared/my-script"),
        ]
        pace.choose(mine, at: at(1))
        for other in others { #expect(!pace.allows(other, at: at(1))) }
        #expect(pace.allows(mine, at: at(1)))
        pace.ended(mine, approved: false, at: at(2))
        #expect(!pace.allows(mine, at: at(3)))
    }

    @Test func aChoiceExpiresAfterFiveMinutes() {
        var pace = paused([tool, tool, tool, tool])
        pace.hold(tool, at: at(1), queueIsFull: false)
        pace.choose(tool, at: at(10))
        #expect(pace.heldBack(at: at(309), queueIsFull: false) == [.init(app: tool, isChosen: true)])
        #expect(pace.allows(tool, at: at(309)))
        #expect(!pace.allows(tool, at: at(310)))
        #expect(pace.heldBack(at: at(310), queueIsFull: false) == [.init(app: tool, isChosen: false)])
        #expect(pace.heldBack(at: at(480), queueIsFull: false).isEmpty)
    }

    @Test func aProgramThatNeverHadAPromptIsListedBeforeThoseThatAskAgain() {
        var pace = paused((0..<4).map(apple))
        for index in 0..<4 { pace.hold(apple(index), at: at(1), queueIsFull: false) }
        pace.hold(tool, at: at(2), queueIsFull: false)
        for index in 0..<4 { pace.hold(apple(index), at: at(3), queueIsFull: false) }
        #expect(heldApps(pace, at: 3) == [tool] + (0..<4).map(apple))
    }

    @Test func oneSourceWithManyNamesTakesNoPlaceFromAnother() {
        let named = (0..<40).map { Fixture.app(.unproven, name: "Script \($0)") }
        var pace = paused((0..<4).map(apple))
        for app in named { pace.hold(app, at: at(1), queueIsFull: false) }
        pace.hold(tool, at: at(2), queueIsFull: false)
        #expect(heldApps(pace, at: 2).prefix(3) == [named[0], tool, named[1]])
        #expect(heldApps(pace, at: 2).count == ConnectionPace.heldLimit)
    }

    @Test func aProgramThatAsksAgainKeepsItsOneRow() {
        var pace = paused((0..<4).map(apple))
        for index in [5, 6, 5, 6, 5] { pace.hold(apple(index), at: at(1), queueIsFull: false) }
        #expect(heldApps(pace) == [apple(5), apple(6)])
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
        try await prompt.pause()
        let task = try await ask(signer)
        prompt.clock.advance(by: .seconds(60))
        #expect(try await answer(task) == .unanswered)
    }

    /// Ends at once, without a prompt.
    private func isRefused(_ signer: ProgramSigner) async throws -> Bool {
        let shown = prompt.surface.history.count
        let answer = try await within { await prompt.center.askToConnect(Fixture.app(signer), within: .seconds(60)) }
        return answer == .onHold && prompt.surface.history.count == shown
    }

    @Test func theCallerCanTellSilenceADenialAndAPauseApart() async throws {
        let denied = try await ask(team)
        prompt.settle()
        prompt.click(.deny)
        #expect(try await answer(denied) == .denied)
        #expect(try await isRefused(team))
        try await timesOut(.unproven)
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
        #expect(try await answer(tasks[0]) == .unanswered)
        try await prompt.pause()
        for task in tasks.dropFirst() { #expect(try await answer(task) == .onHold) }
        #expect(prompt.center.heldBack == [.init(app: Fixture.app(.unproven), isChosen: false)])
        #expect(prompt.surface.history.count == 1)
        #expect(!prompt.surface.isVisible)
        try await timesOut(team)
    }

    /// The human clicks Deny each time, and the program comes back at once as a new build or under
    /// a new identifier, a hundred times in a minute.
    @Test(arguments: [true, false])
    func aDeniedProgramCannotComeBackAtOnceAsAnother(isUnproven: Bool) async throws {
        for index in 0..<100 {
            let signer = isUnproven ? .unproven : ProgramSigner.team(identifier: "com.example.tool\(index)", team: "ABCDE12345")
            let ended = Counter()
            let task = Task {
                let answer = await prompt.center.askToConnect(Fixture.app(signer), within: .seconds(60))
                ended.add()
                return answer
            }
            try await within { while await prompt.center.openRequests == 0, ended.count == 0 { await Task.yield() } }
            prompt.settle()
            if prompt.surface.isVisible { prompt.click(.deny) }
            #expect(try await answer(task) != .approved)
            prompt.clock.advance(by: .milliseconds(590))
        }
        #expect(prompt.surface.history.count == 1)
    }

    @Test func aPausedProgramTakesNoPlaceInTheQueue() async throws {
        try await timesOut(.unproven)
        let open = try await ask(team)
        for _ in 0..<4 { #expect(try await isRefused(.unproven)) }
        #expect(prompt.center.openRequests == 1)
        prompt.center.cancelAll()
        #expect(try await answer(open) == .unanswered)
    }

    enum Ending: CaseIterable { case denied, timeout, givenUp, stopAll }

    /// Stopping all agents ends the prompt too. If that did not count, it would be back at once.
    @Test(arguments: Ending.allCases)
    func everyEndingWithoutAnApprovalMakesTheProgramWait(ending: Ending) async throws {
        for (round, pause) in [60, 120, 240].enumerated() {
            let task = try await ask(team)
            #expect(prompt.surface.history.count == round + 1)
            prompt.settle()
            switch ending {
            case .denied: prompt.click(.deny)
            case .timeout: prompt.clock.advance(by: .seconds(60))
            case .givenUp: task.cancel()
            case .stopAll: prompt.center.cancelAll()
            }
            #expect(try await answer(task) == (ending == .denied ? .denied : .unanswered))
            prompt.clock.advance(by: .seconds(pause - 1))
            #expect(try await isRefused(team))
            prompt.clock.advance(by: .seconds(1))
        }
    }

    @Test func aQuestionThatWasNeverShownChangesNoPause() async throws {
        let open = try await ask(.apple(identifier: "com.apple.tool"))
        let queued = try await ask(team)
        queued.cancel()
        #expect(try await answer(queued) == .unanswered)
        prompt.center.cancelAll()
        #expect(try await answer(open) == .unanswered)
        try await timesOut(team)
        #expect(try await isRefused(team))
    }

    @Test func aFullQueueIsListedAndAChosenProgramComesNext() async throws {
        var tasks: [Task<PromptAnswer, Never>] = []
        for index in 0..<4 { tasks.append(try await ask(.apple(identifier: "com.apple.tool\(index)"))) }
        #expect(prompt.center.heldBack.isEmpty)
        #expect(try await isRefused(team))
        #expect(prompt.center.heldBack == [.init(app: Fixture.app(team), isChosen: false)])
        prompt.center.choose(Fixture.app(team))
        tasks.append(try await ask(team))
        #expect(prompt.surface.history.count == 1)
        prompt.settle()
        prompt.click(.deny)
        try await prompt.pause()
        #expect(prompt.surface.history.last?.subject == .newApp(Fixture.app(team)))
        prompt.center.cancelAll()
        for task in tasks { _ = try await answer(task) }
    }

    @Test func aQuestionItsCallerWillNotWaitForIsNeverShown() async throws {
        let first = try await ask(team)
        let late = Task { await prompt.center.askToConnect(Fixture.app(.unproven), within: .seconds(60)) }
        try await within { while await prompt.center.openRequests < 2 { await Task.yield() } }
        prompt.clock.advance(by: .seconds(57))
        prompt.settle()
        prompt.click(.approve)
        #expect(try await answer(first) == .approved)
        try await prompt.pause()
        #expect(try await answer(late) == .unanswered)
        #expect(prompt.surface.history.count == 1)
    }
}
