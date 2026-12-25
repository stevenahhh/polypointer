import SeatCore
import SystemKit

enum Act: Sendable {
    case press
    case set(AXSettable, AXContent)
    /// Not done through accessibility.
    case event
}

struct Openings: Hashable, Sendable {
    let windows: Int
    let parts: Set<AXElement>
}

/// The state right before an action.
struct LookBefore: Sendable {
    enum Seen: Sendable {
        /// A part is nil when it was not read well enough to be compared.
        case click(element: NodeContent, vicinity: [NodeContent]?, openings: Openings?, judged: Judgement?)
        case text(AccessibilityDriver.Insertion)
        case position(Double, forward: Bool)
        /// Nothing can show the effect.
        case unreadable
    }

    /// What the last look reads again.
    struct Basis: Sendable {
        let evidence: [Reading]
        let vicinity: Vicinity?
        /// Whose texts must be the ones of the rating.
        var section: Section?
    }

    let act: Act
    let element: AXElement
    let basis: Basis
    let seen: Seen
    let human: AccessibilityDriver.HumanState
    /// The window has to become the main one of its app before the press.
    let needsMain: Bool
    /// Directly after the last look had compared the texts. The rest of a look can take long in a slow app.
    let textsReadAt: Moment

    /// What this look did, and not what it was asked to do: there is a section only when its texts were compared.
    var texts: TextsLook { basis.section == nil ? .notCompared : .compared }
}

extension LookBefore.Seen {
    /// What the action has to change. What differs between the two looks changes by itself and proves
    /// nothing, and neither does what the last look showed already.
    func effect(after first: Self) -> Effect {
        switch (first, self) {
        case (
            .click(let firstElement, let firstVicinity, let firstOpenings, let firstJudged),
            .click(let element, let vicinity, let openings, let judged)
        ):
            .change(
                element: firstElement == element ? element : nil, vicinity: firstVicinity == vicinity ? vicinity : nil,
                openings: firstOpenings == openings ? openings : nil, expectFailed: firstJudged == .fails && judged == .fails)
        case (_, .text(let insertion)):
            .text(insertion.expected, isNew: !insertion.expected.isSameText(as: insertion.before))
        case (.position(let earlier, _), .position(let position, let forward)):
            .position(from: position, forward: forward, isSteady: earlier == position)
        case (_, .unreadable): .unreadable
        case (_, .click), (_, .position):
            preconditionFailure("both looks are taken for the same operation")
        }
    }
}

enum Effect: Sendable {
    /// A part is nil when it changed by itself.
    case change(element: NodeContent?, vicinity: [NodeContent]?, openings: Openings?, expectFailed: Bool)
    case text(String, isNew: Bool)
    case position(from: Double, forward: Bool, isSteady: Bool)
    case unreadable
}

/// A step that may have taken effect, whatever the app answered.
struct Acted: Sendable {
    let element: AXElement
    let vicinity: Vicinity?
    let root: AXElement
    let effect: Effect
    let failure: AXCallFailure?
    /// Read right after the action, so that later moves of the human are not counted. Nil when the
    /// app did not say.
    let disturbances: Set<Disturbance>?
    let changes: Changes
}

extension AXContent {
    var number: Double? {
        guard case .number(let number) = self else { return nil }
        return number
    }
}
