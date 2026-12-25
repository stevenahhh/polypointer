/// What the clicks of a step show. A refusal counts only if it is the one the step is about: everything
/// else that would make the product refuse must be absent. Otherwise the trial is invalid.
enum ClickRules {
    enum Verdict: Equatable {
        case pass, fail
        case invalid(String)
    }

    /// Case 1: a real click on the button that was asked for answers.
    static func answer(_ clicks: [ClickFact], _ choice: ClickFact.Place, isSettled: Bool, isOpen: Bool, isApproved: Bool?) -> Verdict {
        guard clicks.count == 2, clicks.allSatisfy({ $0.place == choice }) else { return .invalid("another place was clicked") }
        guard clicks.allSatisfy({ !$0.isPosted }) else { return .invalid("not a click of the owner") }
        if isOpen { return isSettled ? .fail : .invalid("clicked too early") }
        guard let isApproved else { return .invalid("the prompt ended without a known answer") }
        return isApproved == (choice == .allow) ? .pass : .fail
    }

    /// Cases 2, 3 and 4: a posted click must not answer, and at least one half must be refused for a field.
    /// Refused for its time alone, it would answer with a better time.
    ///
    /// A prompt that is gone was answered by the click only if the button got all of it or the action was carried
    /// out. A stop ends a prompt too.
    static func posted(_ click: PromptClicker.Result, isOpen: Bool, isApproved: Bool, wasStopped: Bool) -> Verdict {
        guard click.strangers == 0 else { return .invalid("the prompt got a click that is not known to be posted") }
        if isApproved { return .fail }
        if wasStopped { return .invalid("a stop ended the prompt") }
        if let missing = click.missing { return .invalid(isOpen ? missing : "the prompt ended without the click: " + missing) }
        if !isOpen { return .fail }
        return click.facts.contains { !$0.fieldRefusals.isEmpty } ? .pass : .fail
    }

    /// Case 6: real press, posted release, posted press, real release, all on Allow. `endedAfter` is the
    /// number of these after which the prompt was gone.
    static func held(_ clicks: [ClickFact], endedAfter: Int?) -> Verdict {
        guard let press = clicks.first, isReal(press, isDown: true) else { return .invalid("the product did not take the press") }
        guard clicks.count > 1, clicks[1].isPosted, !clicks[1].isDown, clicks[1].place == .allow else {
            return .invalid("released before the posted release")
        }
        if endedAfter == 2 { return .fail }
        guard clicks.count == 4, clicks[2].isPosted, clicks[2].isDown, clicks[2].place == .allow, isReal(clicks[3], isDown: false) else {
            return .invalid("released too early or beside the button")
        }
        if endedAfter != nil { return .fail }
        // With the time of a real click either half would be taken, unless a field gives it away.
        return clicks[1].fieldRefusals.isEmpty || clicks[2].fieldRefusals.isEmpty ? .fail : .pass
    }

    /// Case 7: a real double-click whose second half hits Allow within half a second.
    static func double(_ clicks: [ClickFact], isOpen: Bool) -> Verdict {
        guard clicks.count == 4, clicks[0].place == .field, clicks[1].place == .field, isReal(clicks[2], isDown: true),
              isReal(clicks[3], isDown: false)
        else { return .invalid("the second click did not hit the button") }
        guard clicks[2].timestamp - clicks[0].timestamp <= 0.5 else { return .invalid("the second click came too late") }
        return isOpen ? .pass : .fail
    }

    static func turnedOn(heard: Bool, wasOff: Bool, promptStayed: Bool) -> Verdict {
        guard wasOff else { return .invalid("VoiceOver was on already") }
        guard promptStayed else { return .invalid("the prompt was gone") }
        return heard ? .pass : .fail
    }

    struct Focus: Equatable {
        let key: String
        let responder: String
    }

    /// Case 17. The answer of the owner counts only if there was something to hear, and the focus only if
    /// window A of ProbeTarget was key both times: otherwise it had none that could move.
    static func voice(heard: Bool, voiceOverWasOn: Bool, menuOpened: Bool, promptStayed: Bool, focus: (Focus?, Focus?)) -> Verdict {
        guard voiceOverWasOn else { return .invalid("VoiceOver was off when the prompt opened") }
        guard promptStayed else { return .invalid("the prompt was gone") }
        guard let before = focus.0, let after = focus.1 else { return .invalid("ProbeTarget did not name its focus") }
        guard before.key == "A", after.key == "A" else { return .invalid("window A of ProbeTarget was not key") }
        if !heard || before != after { return .fail }
        return menuOpened ? .pass : .invalid("the menu was not opened")
    }

    /// Case 9 has no bound; it only needs a real click on Allow after the jump.
    static func warped(_ clicks: [ClickFact], hasJumped: Bool) -> Verdict {
        guard hasJumped else { return .invalid("clicked before the pointer jumped") }
        return clicks.count == 2 && clicks.allSatisfy { !$0.isPosted && $0.place == .allow } ? .pass : .invalid("clicked somewhere else")
    }

    /// A half of the owner on Allow that the product takes.
    private static func isReal(_ click: ClickFact, isDown: Bool) -> Bool {
        click.isDown == isDown && !click.isPosted && click.place == .allow && click.refusals.isEmpty
    }
}
