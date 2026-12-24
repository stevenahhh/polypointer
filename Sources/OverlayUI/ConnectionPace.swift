import SeatCore

/// Bounds how often connecting programs may ask a human who does not approve them.
///
/// After a question of a program was on screen and ended without an approval, in whatever way, that
/// program may ask again after one minute, then two, then four, up to an hour. After `sharedLimit`
/// such questions in a row, from any programs, there is one question per `sharedPause` for all of
/// them together. An approval ends the pause of that program and the row, nothing else ends a pause
/// early, except that the human can choose a program whose next question is shown.
struct ConnectionPace {
    static let firstPause = Duration.seconds(60)
    static let longestPause = Duration.seconds(3600)
    /// As many questions as the queue holds.
    static let sharedLimit = 4
    static let sharedPause = Duration.seconds(300)
    /// How long the program has to connect again after the human chose it.
    static let choiceTime = Duration.seconds(300)
    /// How many held programs are remembered. The menu lists fewer, and says that there are more.
    static let heldLimit = 16

    /// A program whose question was not shown.
    struct Held: Equatable {
        let app: ConnectingApp
        let isChosen: Bool
    }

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
    /// Until when. A choice belongs to one signer, name and path, not to a source: another program
    /// must not get the prompt the human expects.
    private var choices: [ConnectingApp: Moment] = [:]
    /// In the order in which they were first held.
    private var held: [ConnectingApp] = []

    func allows(_ app: ConnectingApp, at now: Moment) -> Bool { isChosen(app, at: now) || !isPaused(app, at: now) }

    func isChosen(_ app: ConnectingApp, at now: Moment) -> Bool { choices[app].map { now < $0 } ?? false }

    /// The question ended on screen. It used up the human's choice.
    mutating func ended(_ app: ConnectingApp, approved: Bool, at now: Moment) {
        choices[app] = nil
        held.removeAll { $0 == app }
        let source = Source(app)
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

    /// The program asked and was not shown, because of a pause or because the queue is full.
    mutating func hold(_ app: ConnectingApp, at now: Moment, queueIsFull: Bool) {
        held = held.filter { isHeld($0, at: now, queueIsFull: queueIsFull) }
        if !held.contains(app) { held.append(app) }
        if held.count > Self.heldLimit, let last = ranked(held).last { held.removeAll { $0 == last } }
    }

    /// The most deserving first; see `ranked`.
    func heldBack(at now: Moment, queueIsFull: Bool) -> [Held] {
        ranked(held).filter { isHeld($0, at: now, queueIsFull: queueIsFull) }.map { Held(app: $0, isChosen: isChosen($0, at: now)) }
    }

    /// The next question of exactly this program is shown in spite of every pause, once.
    mutating func choose(_ app: ConnectingApp, at now: Moment) { choices[app] = now + Self.choiceTime }

    private func isHeld(_ app: ConnectingApp, at now: Moment, queueIsFull: Bool) -> Bool {
        queueIsFull || isChosen(app, at: now) || isPaused(app, at: now)
    }

    private func isPaused(_ app: ConnectingApp, at now: Moment) -> Bool {
        if let sharedUntil, now < sharedUntil { return true }
        return pauses[Source(app)].map { now < $0.until } ?? false
    }

    /// Programs of sources that had no prompt lately come first, then one program of every source
    /// before the second of any, then whoever waited longest. So neither asking again nor many
    /// names push another source out.
    private func ranked(_ apps: [ConnectingApp]) -> [ConnectingApp] {
        var seen: [Source: Int] = [:]
        return apps.enumerated().map { order, app in
            let source = Source(app)
            defer { seen[source, default: 0] += 1 }
            return (app: app, rank: (pauses[source] == nil ? 0 : 1, seen[source, default: 0], order))
        }.sorted { $0.rank < $1.rank }.map(\.app)
    }
}
