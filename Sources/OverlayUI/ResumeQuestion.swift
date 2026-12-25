import SeatCore

/// Asks the person whether the agents may go on. A menu item can be pressed through accessibility or a synthetic click, so
/// resuming goes through the prompt, whose clicks are checked. What that check can miss is written at `HardwareInputPolicy`.
@MainActor
final class ResumeQuestion {
    private let prompts: PromptCenter
    private let control: StopControl
    private let refresh: @MainActor () -> Void
    /// The question came up by itself, and nobody has let the agents go on since.
    private var wasOffered = false

    init(prompts: PromptCenter, control: StopControl, refresh: @escaping @MainActor () -> Void) {
        self.prompts = prompts
        self.control = control
        self.refresh = refresh
    }

    @discardableResult
    func ask(after cause: StopCause?) -> Task<Void, Never> {
        let mark = control.mark
        return Task {
            // A stop that came before the prompt could open did not find it to close it.
            guard control.mark == mark else { return }
            guard await prompts.answer(.resume(after: cause)) == .approved else { return }
            wasOffered = false
            await control.resume(decidedAfter: mark).value
            // The engine sends no event for a resume that changes nothing.
            refresh()
        }
    }

    /// The person is back, and `state` is what the engine says now. Asks if the agents were stopped only because nobody could
    /// see them, and one of them holds a window. Once, so whoever said no is not asked again at every return.
    /// `mark` is from before the look at the engine: after any stop since then the person may be gone again.
    func offer(in state: EngineSnapshot, seenAfter mark: StopControl.Mark) async {
        guard control.mark == mark, !wasOffered, let cause = state.stopCause, cause.isAbsence,
              state.seats.contains(where: { $0.lease != nil }) else { return }
        wasOffered = true
        await ask(after: cause).value
        // Another stop ended the question before its answer, as when the screen locks just after the Mac woke up.
        if control.mark != mark { wasOffered = false }
    }
}

private extension StopCause {
    /// Nobody could see the agents. The engine keeps the first cause, so this is false when the person stopped them and then left.
    var isAbsence: Bool {
        switch self {
        case .macSlept, .screenLocked, .otherUser: true
        case .humanStop, .screenLockUnknown, .notResponding, .humanTookFocus, .humanFocusUnknown: false
        case .seatClosed, .windowClosed, .leaseDenied, .cancelled: false
        }
    }
}
