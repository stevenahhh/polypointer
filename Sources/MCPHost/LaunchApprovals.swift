import SeatCore

/// What the person decided about an app that asked to connect.
public struct LaunchDecision: Hashable, Sendable {
    public let app: LaunchingApp
    public let isAllowed: Bool
}

/// Asks the human once per verified launching app and remembers the answer until the host exits or the human takes
/// it back. Connections that arrive while the question is open share it. A question without an approval or a
/// denial is not remembered, so a later connection asks again.
actor LaunchApprovals {
    private let prompt: any LaunchPrompt
    private let clock: any EngineClock
    private let timeout: Duration
    /// In the order of the answers.
    private var decisions: [LaunchDecision] = [] { didSet { report.yield(decisions) } }
    private var questions: [LaunchIdentity: Task<LaunchAnswer, Never>] = [:]
    private var closed = false
    /// All decisions after every change, until the end. A slow reader gets the last ones.
    nonisolated let changes: AsyncStream<[LaunchDecision]>
    private let report: AsyncStream<[LaunchDecision]>.Continuation

    init(prompt: any LaunchPrompt, clock: any EngineClock, timeout: Duration) {
        self.prompt = prompt
        self.clock = clock
        self.timeout = timeout
        (changes, report) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func answer(for app: LaunchingApp) async -> LaunchAnswer {
        guard !closed else { return .unanswered }
        if let known = decisions.first(where: { $0.app.identity == app.identity }) { return known.isAllowed ? .approved : .denied }
        let question = questions[app.identity] ?? ask(app)
        if case .value(let answer) = await race(until: nil, on: clock, { await question.value }) { return answer }
        return .unanswered
    }

    /// Ends every open question without an answer and asks no new one.
    func close() {
        closed = true
        for question in questions.values { question.cancel() }
        report.finish()
    }

    func deny(_ identity: LaunchIdentity) {
        decisions = decisions.map { $0.app.identity == identity ? LaunchDecision(app: $0.app, isAllowed: false) : $0 }
    }

    func forget(_ identity: LaunchIdentity) { decisions.removeAll { $0.app.identity == identity } }

    private func ask(_ app: LaunchingApp) -> Task<LaunchAnswer, Never> {
        let question = Task { [prompt, clock, timeout] () -> LaunchAnswer in
            let raced = await race(until: clock.now + timeout, on: clock, { await prompt.ask(LaunchRequest(app: app)) })
            var answer = LaunchAnswer.unanswered
            if case .value(let given) = raced { answer = given }
            switch answer {
            case .approved, .denied: decisions.append(LaunchDecision(app: app, isAllowed: answer == .approved))
            case .unanswered, .onHold: break
            }
            questions[app.identity] = nil
            return answer
        }
        questions[app.identity] = question
        return question
    }
}
