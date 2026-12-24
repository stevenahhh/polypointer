import SeatCore

/// What the reader found around an element.
struct Around: Hashable, Sendable {
    let inItem: ElementSignals.InItem
    let inDialogOrBar: ElementSignals.InDialogOrBar
    let surroundings: Surroundings

    /// Whether an approval for `before` still holds. The texts count only where they tell items apart: outside of
    /// one, a form may show a hint when its field gets the focus. In an item every change counts, so one with a
    /// price that keeps changing cannot be pressed.
    func stillFits(_ before: Around) -> Bool {
        if before.inItem == .no, inItem == .no { return inDialogOrBar == before.inDialogOrBar }
        return self == before
    }

    /// Anything that could not be read is unknown, never empty. The reader leaves out what changes by its
    /// element or role, and here goes what changes by its wording. An item that nothing else names is unknown.
    init(_ answer: JSONValue?) {
        inItem = answer?["inItem"]?.string.flatMap(ElementSignals.InItem.init) ?? .unknown
        inDialogOrBar = answer?["inDialogOrBar"]?.string.flatMap(ElementSignals.InDialogOrBar.init) ?? .unknown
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
