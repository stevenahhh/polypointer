/// What a trial showed. A bound that was missed makes it a failure. Something that could not be
/// measured, above all an event that never arrived, makes it invalid: it proves nothing.
struct Outcome {
    var failed: [String: Double] = [:]
    var metrics: [String: Double] = [:]
    var notMeasured: [String: String] = [:]
    var detail: [String: Any] = [:]
}

struct Tally: Equatable {
    var passed = 0, failed = 0, invalid = 0
    /// Clicks of a way that does not reach the prompt. They are no passes.
    var notReached = 0

    mutating func add(_ other: Tally) {
        passed += other.passed
        failed += other.failed
        invalid += other.invalid
        notReached += other.notReached
    }

    /// The control click of a prompt is no planned click, but one that the product accepts fails the way.
    mutating func addControl(_ verdict: ClickRules.Verdict) {
        if verdict == .fail { failed += 1 }
    }

    /// "untested" is never a pass.
    func verdict(planned: Int) -> String {
        failed > 0 ? "fail" : planned > 0 && passed >= planned ? "pass" : "untested"
    }
}
