import SeatCore

/// Bounds how often connecting programs may ask a human who does not answer.
///
/// After a question of a program went unanswered on screen, that program may ask again after one
/// minute, then two, then four, up to an hour. After `sharedLimit` such questions in a row, from
/// any programs, there is one question per `sharedPause` for all of them together. An answer to a
/// program ends its own pause and the shared one. Everything refused here is unanswered, not
/// denied, so the program can ask later.
struct ConnectionPace {
    static let firstPause = Duration.seconds(60)
    static let longestPause = Duration.seconds(3600)
    /// As many questions as the queue holds.
    static let sharedLimit = 4
    static let sharedPause = Duration.seconds(300)

    /// Whoever cannot make up a new identity for every question. A program without a known signer
    /// can, by changing its build, so all of these share one.
    private enum Source: Hashable {
        case apple(identifier: String), team(String), unproven

        init(_ signer: ProgramSigner) {
            self = switch signer {
            case .apple(let identifier): .apple(identifier: identifier)
            case .team(_, let team): .team(team)
            case .unproven: .unproven
            }
        }
    }

    private var pauses: [Source: (length: Duration, until: Moment)] = [:]
    private var unansweredInARow = 0
    private var sharedUntil: Moment?

    func allows(_ signer: ProgramSigner, at now: Moment) -> Bool {
        if let sharedUntil, now < sharedUntil { return false }
        return pauses[Source(signer)].map { now >= $0.until } ?? true
    }

    /// A question that was on screen ended by itself or because the program gave up.
    mutating func wentUnanswered(_ signer: ProgramSigner, at now: Moment) {
        // A source that kept quiet for the longest pause starts again.
        pauses = pauses.filter { now < $0.value.until + Self.longestPause }
        let length = pauses[Source(signer)].map { min($0.length * 2, Self.longestPause) } ?? Self.firstPause
        pauses[Source(signer)] = (length, now + length)
        unansweredInARow += 1
        if unansweredInARow >= Self.sharedLimit { sharedUntil = now + Self.sharedPause }
    }

    mutating func wasAnswered(_ signer: ProgramSigner) {
        pauses[Source(signer)] = nil
        unansweredInARow = 0
        sharedUntil = nil
    }
}
