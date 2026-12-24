import SeatCore

/// Asks the human once per launching app and remembers the answer until the host exits.
/// Connections that arrive while the question is open share it. A question nobody answered in time
/// is not an answer, so a later connection asks again.
actor LaunchApprovals {
    private let prompt: any LaunchPrompt
    private let clock: any EngineClock
    private let timeout: Duration
    private var answers: [String: ConfirmationAnswer] = [:]
    private var questions: [String: Task<ConfirmationAnswer?, Never>] = [:]

    init(prompt: any LaunchPrompt, clock: any EngineClock, timeout: Duration) {
        self.prompt = prompt
        self.clock = clock
        self.timeout = timeout
    }

    /// Nil when the question ended without an answer.
    func answer(for app: LaunchingApp) async -> ConfirmationAnswer? {
        let key = app.designatedRequirement
        if let answer = answers[key] { return answer }
        let question = questions[key] ?? ask(app, key: key)
        if case .value(let answer) = await race(until: nil, on: clock, { await question.value }) { return answer }
        return nil
    }

    /// Closes every open question without an answer.
    func cancelQuestions() {
        for question in questions.values { question.cancel() }
    }

    private func ask(_ app: LaunchingApp, key: String) -> Task<ConfirmationAnswer?, Never> {
        let question = Task { [prompt, clock, timeout] () -> ConfirmationAnswer? in
            let raced = await race(until: clock.now + timeout, on: clock, { await prompt.ask(LaunchRequest(app: app)) })
            var answer: ConfirmationAnswer?
            if case .value(let given) = raced { answer = given }
            answers[key] = answer
            questions[key] = nil
            return answer
        }
        questions[key] = question
        return question
    }
}
