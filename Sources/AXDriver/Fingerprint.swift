import SystemKit

/// What tells the person which item an element belongs to. A list may show another item in the same
/// elements, and then nothing but this shows that the target is another one.
///
/// Everything around the target that has a sibling of its kind may be an item: rows, cells, what is
/// directly in a list, and any other element with a sibling of the same role. The outermost one that
/// is a row or that has a sibling holding something like the target counts whole, with all texts and
/// field values in it, also when a list lies in between. The shape of a row is not guessed.
///
/// Any other element with a sibling of its role is only a pane, such as the one beside a sidebar. A
/// pane would end every reference with each new mail, so less of it counts: not what fields contain,
/// not the lists in it, and not its parts that hold something like the target, which are other items.
///
/// A list or a table counts whole only when a sibling of its role holds something like the target.
///
/// Given up are: an item without siblings of its shape when only a field or such a part names it. An
/// element without a sibling of its role, which says nowhere that it is an item, such as the only group
/// beside a list. A heading beside an item, which is not a part of it, such as the title above a group
/// or the section row above its rows. And scroll areas, split views, tab groups and web areas as items,
/// because two of them side by side usually are panes; whether something in one of these is in an item
/// is reported as unknown.
struct Fingerprint: Hashable, Sendable {
    enum Certainty: Hashable, Sendable {
        case known
        /// Not everything was read. Another look may tell.
        case unread
        /// Nothing tells the target from another element. Another look does not help.
        case indistinct
    }

    struct Text: Hashable, Sendable {
        /// What a control says never names an item. When it changes, the item may still be another one.
        /// A passing text changes by itself; see `PassingText`.
        enum Kind: Hashable, Sendable { case text, field, control, passing }

        let kind: Kind
        let text: String
    }

    /// Siblings with the same texts, by their places. `level` is an index in the path to the target.
    struct Twins: Hashable, Sendable {
        let level: Int
        let place: Int
        let places: [Int]
    }

    let texts: [Text]
    let twins: [Twins]
    let certainty: Certainty
    /// The elements of the item whose name the app answers with kAXErrorFailure, as it does every time. They add no text, and an
    /// element whose name is unanswered is not the same as one that has none. They are the elements and not their places in the tree, which
    /// move when anything comes into the window.
    var unanswered: [AXElement] = []
}

/// An element to read again right before an action, with what it showed.
struct Reading: Sendable {
    let element: AXElement
    let texts: [Fingerprint.Text]
    let isInPane: Bool
    /// Nil for a field, and for a title bar button other than the target and for what lies below one; see `isOfWindowButton`.
    let children: [AXElement]?
    /// What a control is set to, which is not among the texts.
    var setting: AXContent?
    /// Its name was answered with kAXErrorFailure.
    var isNameUnanswered = false
    /// Another title bar button than the target, or below one. Parts that say nothing come and go there, so its children are not
    /// compared; a new one that says something is a change.
    var isOfWindowButton = false
    /// Below such a button and says nothing, so it may be gone.
    var maybeGone = false
}

/// The item around an element, or else what directly contains it, as far as it is not a whole window,
/// page or list. A change in it can be the effect of an action on the element.
struct Vicinity: Hashable, Sendable {
    let parent: AXElement
    let member: AXElement
}
