/// What must be true in the leased window: the `expect` of a click, a key press or a drag, and what
/// `wait_for` waits for. It travels with the action to the backend, which evaluates it.
///
/// Every driver and `wait_for` support both kinds and follow the same rules:
/// - `textPresent` holds when `text` is a substring of the label or value of an element in the
///   window; `textAbsent` holds when it is a substring of none.
/// - `within` limits this to the named element and everything inside it. Without it the whole
///   window counts.
/// - Bring both sides to Unicode normalization form C and compare scalar by scalar. Case counts.
///   Korean text can arrive decomposed, and an unnormalized comparison would miss it.
/// - Evaluate before the action as well. A condition that already held proves nothing, so it never
///   makes a receipt `done`; without other proof the action is `uncertain`.
/// - When the element named by `within` can no longer be found after the action, the action is
///   `uncertain`, never `done`: an element that is gone proves neither kind.
/// - The value of a secure text field never takes part, for either kind: evaluate as if the field
///   had no value, only a label. Neither the outcome, nor when it comes, nor the observation may
///   depend on that value or its length. Otherwise an agent could guess a password piece by piece.
/// - When `within` names a secure text field, or an element whose only values are in such fields,
///   the condition cannot be judged, and neither kind ever holds, whatever the labels say. The
///   driver then returns what it returns for any condition that does not hold: the action is
///   `uncertain` without other proof, and `wait_for` goes on until its timeout. Its observation may
///   say that a secure field cannot be checked, never whether the text is there.
/// - `wait_for` returns at once when the condition already holds, and fails when `within` is gone.
///
/// The text is the user's content. Descriptions and mirrors leave it out, and it must not be put
/// in an observation, a receipt or a log.
public struct Condition: Hashable, Sendable {
    public enum Kind: Hashable, Sendable, CaseIterable {
        case textPresent, textAbsent
    }

    public let kind: Kind
    public let text: String
    public let within: ElementRef?

    /// Nil when `text` is empty: every element would contain it.
    public init?(_ kind: Kind, text: String, within: ElementRef? = nil) {
        guard !text.isEmpty else { return nil }
        self.kind = kind
        self.text = text
        self.within = within
    }
}

extension Condition: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: ["kind": kind, "within": within as Any], displayStyle: .struct)
    }

    public var description: String { "\(kind)(\(text.count) characters)" }

    public var debugDescription: String { description }
}
