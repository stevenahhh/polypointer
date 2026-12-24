import SeatCore

/// What the reader found around an element.
struct Around: Hashable, Sendable {
    let inItem: ElementSignals.InItem
    /// What tells a person what the element is about.
    let surroundings: Surroundings
    /// The names of the other controls there, and the number of changes of each field, box and list.
    private let rest: [String]
    private let states: String

    /// Whether an approval for `before` still holds. Every change counts, so an item with a price that keeps changing
    /// cannot be pressed. Only while text goes into a field outside of an item they may change: many forms show a hint
    /// when their field gets the focus.
    func stillFits(_ before: Around, isTyping: Bool) -> Bool {
        (isTyping && before.inItem == .no && inItem == .no) || self == before
    }

    /// Anything that could not be read is unknown, never empty. What changes by its wording is left out. An item that
    /// nothing else names is unknown.
    init(_ answer: JSONValue?) {
        inItem = answer?["inItem"]?.string.flatMap(ElementSignals.InItem.init) ?? .unknown
        rest = (answer?["rest"]?.array ?? []).compactMap(\.string).filter { !Surroundings.changesByItself($0) }
        states = answer?["states"]?.string ?? ""
        guard inItem != .unknown, let given = answer?["texts"]?.array else {
            surroundings = .unknown
            return
        }
        let texts = given.compactMap(\.string)
        let steady = Surroundings(texts.filter { !Surroundings.changesByItself($0) })
        let isNameless = inItem == .yes && steady.texts?.isEmpty != false
        surroundings = isNameless || texts.count != given.count ? .unknown : steady
    }
}
