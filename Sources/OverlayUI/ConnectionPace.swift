import SeatCore

/// Bounds how often connecting programs may ask a human who does not approve them.
///
/// After a question of a program was on screen and ended without an approval, in whatever way, that
/// program may ask again after one minute, then two, then four, up to an hour. After `sharedLimit`
/// such questions in a row, from any programs, there is one question per `sharedPause` for all of
/// them together. An approval ends the pause of that program and the row, nothing else ends a pause
/// early, except that the human can let a program through once.
struct ConnectionPace {
    static let firstPause = Duration.seconds(60)
    static let longestPause = Duration.seconds(3600)
    /// As many questions as the queue holds.
    static let sharedLimit = 4
    static let sharedPause = Duration.seconds(300)
    /// How many programs the menu lists.
    static let heldLimit = 4

    /// Whoever cannot make up a new identity for every question. A team chooses its identifiers, and
    /// a program without a known signer changes its build, so each of these is one source.
    private enum Source: Hashable {
        case apple(identifier: String), team(String), unproven

        init(_ app: ConnectingApp) {
            self = switch app.signer {
            case .apple(let identifier): .apple(identifier: identifier)
            case .team(_, let team): .team(team)
            case .unproven: .unproven
            }
        }
    }

    private var pauses: [Source: (length: Duration, until: Moment)] = [:]
    private var refusedInARow = 0
    private var sharedUntil: Moment?
    private var letThrough: Set<Source> = []
    private var held: [ConnectingApp] = []

    func allows(_ app: ConnectingApp, at now: Moment) -> Bool {
        if letThrough.contains(Source(app)) { return true }
        if let sharedUntil, now < sharedUntil { return false }
        return pauses[Source(app)].map { now >= $0.until } ?? true
    }

    /// The question ended on screen. It used up what the human let through.
    mutating func ended(_ app: ConnectingApp, approved: Bool, at now: Moment) {
        let source = Source(app)
        letThrough.remove(source)
        held.removeAll { Source($0) == source }
        // A source that kept quiet for the longest pause starts again.
        pauses = pauses.filter { now < $0.value.until + Self.longestPause }
        if approved {
            pauses[source] = nil
            refusedInARow = 0
            return
        }
        let length = pauses[source].map { min($0.length * 2, Self.longestPause) } ?? Self.firstPause
        pauses[source] = (length, now + length)
        refusedInARow += 1
        if refusedInARow >= Self.sharedLimit { sharedUntil = now + Self.sharedPause }
    }

    /// The program asked during a pause. The menu lists the latest ones, one per source.
    mutating func hold(_ app: ConnectingApp) {
        held.removeAll { Source($0) == Source(app) }
        held.insert(app, at: 0)
        held = Array(held.prefix(Self.heldLimit))
    }

    func heldBack(at now: Moment) -> [ConnectingApp] { held.filter { !allows($0, at: now) } }

    /// The next question of this source is shown in spite of every pause, once.
    mutating func letNextThrough(_ app: ConnectingApp) { letThrough.insert(Source(app)) }
}
