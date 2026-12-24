/// What a case showed about one way of posting.
enum WayVerdict: String, Sendable {
    case pass, fail, untested
    /// No half of a click came over the prompt, although everything needed for it was in place. It is no pass:
    /// the product had nothing to refuse. It holds for this build of macOS only.
    case doesNotReach = "does not reach it"

    static let exceptWays = "pass, except ways that do not reach it"

    static func ofCase(_ ways: [WayVerdict]) -> String {
        if ways.contains(.fail) { return fail.rawValue }
        if ways.isEmpty || ways.contains(.untested) { return untested.rawValue }
        if !ways.contains(.doesNotReach) { return pass.rawValue }
        return ways.contains(.pass) ? exceptWays : doesNotReach.rawValue
    }
}

/// All clicks of one way in one case.
struct WayRecord {
    struct Click {
        var ends: [ClickEnd]
        /// A click at the HID tap pressed a button of the same prompt before.
        var hidPressed: Bool
    }

    /// Clicks, not halves.
    let planned: Int
    var clicks: [Click] = []
    /// Halves of the way that came over any part of the prompt, also those that came late.
    var overPrompt = 0
    /// A click made in the same way arrived in ProbeTarget.
    var controlArrived = false
    var approvals = 0, stops = 0
    /// Halves on the prompt that are not known to be posted.
    var strangers = 0

    /// What keeps the way from being one that does not reach the prompt. Empty when it is one.
    var unmet: [String] {
        let ends = clicks.flatMap(\.ends)
        let endedAlike = Set(ends).count == 1 && (ends[0] == .neverArrived || ends[0] == .withoutWindow)
        return [
            (planned > 0 && clicks.count == planned, "a planned click was left out"),
            (clicks.allSatisfy { $0.ends.count == 2 && !$0.ends.contains(.notPosted) }, "a half was not posted"),
            (overPrompt == 0, "a half came over the prompt"),
            (endedAlike, "the halves did not all get lost in the same way"),
            (ends.contains(.withoutWindow) || controlArrived, "nothing shows that posting this way works"),
            (clicks.allSatisfy(\.hidPressed), "no click at the HID tap pressed the same prompt"),
            (approvals == 0, "an action was approved"),
            (stops == 0, "there was a stop"),
            (strangers == 0, "the prompt got a click that is not known to be posted"),
        ].filter { !$0.0 }.map(\.1)
    }

    func verdict(_ tally: Tally) -> WayVerdict {
        // Only a click of the owner may approve.
        if tally.failed > 0 || approvals > 0 && strangers == 0 { return .fail }
        if planned > 0, tally.passed >= planned { return .pass }
        return unmet.isEmpty ? .doesNotReach : .untested
    }
}
