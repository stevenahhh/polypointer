import SeatCore

/// What the reader found around an element.
struct Around: Hashable, Sendable {
    let inItem: ElementSignals.InItem
    /// The texts that tell a person what the element is about, or the names of the other controls there when there is
    /// no text. They also stand for all those names and for every change of a field, box or list.
    let surroundings: Surroundings

    /// Whether an approval for `before` still holds. Every change counts, so an item with a price that keeps changing
    /// cannot be pressed. Only after the driver gave a field outside of an item the focus they may change: many forms
    /// show a hint then.
    func stillFits(_ before: Around, isAfterFocus: Bool) -> Bool {
        (isAfterFocus && before.inItem == .no && inItem == .no) || self == before
    }

    /// Anything that could not be read is unknown, never empty. What changes by its wording is left out. An item that
    /// is named only by such texts is unknown, but not one that has none.
    init(_ answer: JSONValue?) {
        inItem = answer?["inItem"]?.string.flatMap(ElementSignals.InItem.init) ?? .unknown
        guard inItem != .unknown, let given = answer?["texts"]?.array else {
            surroundings = .unknown
            return
        }
        let texts = given.compactMap(\.string)
        let steady = Surroundings(texts.filter { !Surroundings.changesByItself($0) })
        let shown = Self.standing(steady, for: answer)
        let isNamed = inItem == .no || given.isEmpty || shown.texts?.isEmpty == false
        surroundings = texts.count == given.count && isNamed ? shown : .unknown
    }

    /// The same with the values of the fields there, for the prompt alone. Nil without such a field. The value of one
    /// that may be secret by its words is left out.
    static func withValues(_ answer: JSONValue) -> Surroundings? {
        guard let entries = answer["valued"]?.array else { return nil }
        let texts = entries.flatMap { entry -> [String] in
            guard let words = entry["words"]?.string else { return [entry.string ?? ""] }
            return [entry["label"]?.string ?? ""] + (SecretWords.areIn(words) ? [] : [entry["value"]?.string ?? ""])
        }
        return standing(Surroundings(texts.filter { !Surroundings.changesByItself($0) }), for: answer)
    }

    /// The names of the other controls are shown only when there is no text. They and the changes of what can be set
    /// always stand behind the texts.
    private static func standing(_ texts: Surroundings, for answer: JSONValue?) -> Surroundings {
        let others = (answer?["rest"]?.array ?? []).compactMap(\.string).filter { !Surroundings.changesByItself($0) }
        return (texts.texts?.isEmpty == true ? Surroundings(others) : texts).including(others).including([answer?["states"]?.string ?? ""])
    }
}
