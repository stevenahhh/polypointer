import SeatCore
import Synchronization

/// Which check an event had reached, and when, so that a refusal can be explained. Only ProbeDriver connects one; the
/// product keeps none. It holds the names below and the role of what lies at the point, never a text of an app.
public final class EventTrail: Sendable {
    public enum Check: String, Sendable {
        case findWindow, askPoint, whatIsThere, findTarget, askControls, readTarget, findWindowAgain, checkTarget, askPerson
        case compareTexts, comparePlace, seeWindow, startWatch, ticket, post, posted
        /// Inside `checkTarget`: the path to the element, the children and the texts of what tells its item, the element itself.
        case checkPath, checkChildren, checkTexts, checkContent, checkItem
        /// The refusal that the first look of the action saved is thrown after the last look of the element passed.
        case firstLookFailed
    }

    /// What kept two looks at an element from being the same, by name. Never a text or a value of an app.
    public enum Part: String, Sendable {
        case unreadLabel, unreadIdentifier, unreadValue, itemNotWhole, itemUnread
        case roleDiffers, labelDiffers, identifierDiffers, textDiffers, fingerprintDiffers
    }

    public struct Step: Hashable, Sendable {
        public let check: Check
        public let role: String?
        public let part: Part?
        /// Since `begin`.
        public let after: Duration

        public init(check: Check, role: String?, part: Part? = nil, after: Duration) {
            (self.check, self.role, self.part, self.after) = (check, role, part, after)
        }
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

    public func reach(_ check: Check, role: String? = nil, part: Part? = nil) {
        // An app names its roles itself.
        let known = role.map { role in ["nothing", "no answer"].contains(role) || role.wholeMatch(of: /AX[A-Za-z]{1,40}/) != nil ? role : "other" }
        let now = clock.now
        state.withLock { $0.steps.append(Step(check: check, role: known, part: part, after: now.sinceOrigin - $0.began.sinceOrigin)) }
    }
}
