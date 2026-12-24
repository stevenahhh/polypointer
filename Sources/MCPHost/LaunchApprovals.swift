import SeatCore

/// Asks the human once per verified launching app and remembers the answer until the host exits.
/// Connections that arrive while the question is open share it. A question without an approval or a
/// denial is not remembered, so a later connection asks again.
actor LaunchApprovals {
    private let prompt: any LaunchPrompt
    private let clock: any EngineClock
    private let timeout: Duration
    private var answers: [LaunchIdentity: LaunchAnswer] = [:]
    private var questions: [LaunchIdentity: Task<LaunchAnswer, Never>] = [:]
    private var closed = false

    init(prompt: any LaunchPrompt, clock: any EngineClock, timeout: Duration) {
        self.prompt = prompt
        self.clock = clock
        self.timeout = timeout
    }

    func answer(for app: LaunchingApp) async -> LaunchAnswer {
        guard !closed else { return .unanswered }
        if let answer = answers[app.identity] { return answer }
        let question = questions[app.identity] ?? ask(app)
        if case .value(let answer) = await race(until: nil, on: clock, { await question.value }) { return answer }
        return .unanswered
    }

    /// Ends every open question without an answer and asks no new one.
    func close() {
        closed = true
        for question in questions.values { question.cancel() }
    }

    private func ask(_ app: LaunchingApp) -> Task<LaunchAnswer, Never> {
        let question = Task { [prompt, clock, timeout] () -> LaunchAnswer in
            let raced = await race(until: clock.now + timeout, on: clock, { await prompt.ask(LaunchRequest(app: app)) })
            var answer = LaunchAnswer.unanswered
            if case .value(let given) = raced { answer = given }
            switch answer {
            case .approved, .denied: answers[app.identity] = answer
            case .unanswered, .onHold: break
            }
            questions[app.identity] = nil
            return answer
        }
        questions[app.identity] = question
        return question
    }
}
