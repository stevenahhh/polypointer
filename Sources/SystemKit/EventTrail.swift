import SeatCore
import Synchronization

/// Which check an event had reached, and when, so that a refusal can be explained. Only ProbeDriver connects one; the
/// product keeps none. It holds the names below and the role of what lies at the point, never a text of an app.
public final class EventTrail: Sendable {
    public enum Check: String, Sendable {
        case findWindow, askPoint, whatIsThere, findTarget, askControls, readTarget, findWindowAgain, checkTarget, askPerson
        case compareTexts, comparePlace, seeWindow, startWatch, ticket, post, posted
        /// Inside `checkTarget`: the path to the element, the children and the texts of what tells its item, the element itself.
        case checkPath, checkChildren, checkTexts, checkContent
    }

    public struct Step: Hashable, Sendable {
        public let check: Check
        public let role: String?
        /// Since `begin`.
        public let after: Duration

        public init(check: Check, role: String?, after: Duration) { (self.check, self.role, self.after) = (check, role, after) }
    }

    private let clock: any EngineClock
    private let state: Mutex<(began: Moment, steps: [Step])>

    public init(clock: any EngineClock) {
        self.clock = clock
        state = Mutex((clock.now, []))
    }

    /// The last one is where it ended.
    public var steps: [Step] { state.withLock { $0.steps } }

    public func begin() { state.withLock { $0 = (clock.now, []) } }

    public func reach(_ check: Check, role: String? = nil) {
        // An app names its roles itself.
        let known = role.map { role in ["nothing", "no answer"].contains(role) || role.wholeMatch(of: /AX[A-Za-z]{1,40}/) != nil ? role : "other" }
        let now = clock.now
        state.withLock { $0.steps.append(Step(check: check, role: known, after: now.sinceOrigin - $0.began.sinceOrigin)) }
    }
}
