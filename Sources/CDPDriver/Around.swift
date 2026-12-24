import SeatCore

/// What the reader found around an element.
struct Around: Hashable, Sendable {
    let inItem: ElementSignals.InItem
    /// The texts that tell a person what the element is about. They also stand for the names of the other controls
    /// there and for every change of a field, box or list.
    let surroundings: Surroundings

    /// Whether an approval for `before` still holds. Every change counts, so an item with a price that keeps changing
    /// cannot be pressed. Only after the driver gave a field outside of an item the focus they may change: many forms
    /// show a hint then.
    func stillFits(_ before: Around, isAfterFocus: Bool) -> Bool {
        (isAfterFocus && before.inItem == .no && inItem == .no) || self == before
    }

    /// Anything that could not be read is unknown, never empty. What changes by its wording is left out. An item that
    /// nothing else names is unknown.
    init(_ answer: JSONValue?) {
        inItem = answer?["inItem"]?.string.flatMap(ElementSignals.InItem.init) ?? .unknown
        guard inItem != .unknown, let given = answer?["texts"]?.array else {
            surroundings = .unknown
            return
        }
        let texts = given.compactMap(\.string)
        let steady = Surroundings(texts.filter { !Surroundings.changesByItself($0) })
        guard texts.count == given.count, inItem == .no || steady.texts?.isEmpty == false else {
            surroundings = .unknown
            return
        }
        let others = (answer?["rest"]?.array ?? []).compactMap(\.string).filter { !Surroundings.changesByItself($0) }
        surroundings = steady.including(others).including([answer?["states"]?.string ?? ""])
    }
}
