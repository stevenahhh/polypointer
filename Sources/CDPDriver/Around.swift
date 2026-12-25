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
        let own = given.compactMap { Text($0, showsValue: false) }
        let shown = Self.told(own, answer)
        let isNamed = inItem == .no || given.isEmpty || shown.texts?.isEmpty == false
        surroundings = own.count == given.count && isNamed ? shown : .unknown
    }

    /// The same with the values of the fields, there and elsewhere on the page, for the prompt alone. Nil without a field.
    static func withValues(_ answer: JSONValue) -> Surroundings? {
        let given = answer["texts"]?.array ?? [], far = answer["far"]?.array ?? []
        guard !far.isEmpty || (answer["unsaidFar"]?.int ?? 0) > 0 || given.contains(where: { $0["label"] != nil }) else { return nil }
        return told(
            given.compactMap { Text($0, showsValue: true) }, far: far.compactMap { Text($0, showsValue: true) },
            unsaid: answer["unsaidFar"]?.int ?? 0, answer
        )
    }

    /// One text of the prompt. A field is one, "Amount: 50000", so that no field takes the place of another one.
    private struct Text {
        enum Rank: Int { case amount, number, value, choice, text }

        /// Of a longer label only the start is told, or the value would find no place in the line.
        private static let longestLabel = 16

        /// Empty when nothing can be said of a field.
        let text: String
        var isHidden = false
        var rank = Rank.text
        /// It stands first in its item, which often is the name of the item.
        var isName = false

        init(_ text: String) { self.text = text }

        init?(_ entry: JSONValue, showsValue: Bool) {
            guard let label = entry["label"]?.string else {
                guard let text = entry.string else { return nil }
                self.text = text
                return
            }
            let value = entry["value"]?.string ?? "", isChoice = entry["isChoice"]?.bool == true
            isHidden = entry["secret"]?.bool != false || SecretWords.areIn(label) || SecretWords.areIn(entry["words"]?.string ?? "")
            // A list of choices without a name was never more than what it shows.
            guard !isHidden, !value.isEmpty, showsValue || (isChoice && label.isEmpty) else {
                text = label
                rank = isHidden && showsValue ? .value : .text
                return
            }
            let start = label.count > Self.longestLabel ? label.prefix(Self.longestLabel - 1) + "\u{2026}" : label[...]
            text = start.isEmpty ? value : "\(start): \(value)"
            guard showsValue else { return }
            let hasNumber = value.unicodeScalars.contains { $0.properties.generalCategory == .decimalNumber }
            rank = AmountWords.areIn(label) ? .amount : isChoice ? .choice : hasNumber ? .number : .value
        }
    }

    /// The text nearest to the target always keeps a place, and so does the name of its item. Then come amounts, fields with
    /// a number and the others, near ones first. What finds no place is counted, and so is a field of which nothing can
    /// be said. The names of the other controls are shown only when there is no text. They and the changes of what can be
    /// set always stand behind the texts, and so do those that find no place: all of it is compared.
    private static func told(_ own: [Text], far: [Text] = [], unsaid: Int = 0, _ answer: JSONValue?) -> Surroundings {
        let others = (answer?["rest"]?.array ?? []).compactMap(\.string).filter { !Surroundings.changesByItself($0) }
        var own = own
        if answer?["inItem"]?.string == "yes", let first = answer?["first"]?.int, own.indices.contains(first) { own[first].isName = true }
        func steady(_ texts: [Text]) -> [Text] { texts.filter { !$0.text.isEmpty && !Surroundings.changesByItself($0.text) } }
        let silent = (own + far).filter(\.text.isEmpty).count
        let near = steady(own).isEmpty ? others.map { Text($0) } : steady(own), all = near + steady(far)
        var shown = all
        if all.count > Surroundings.maxTexts {
            let nearest = near.isEmpty ? [] : [0], name = near.indices.dropFirst().filter { near[$0].isName }.suffix(1)
            let ranked = all.indices.filter { !nearest.contains($0) && !name.contains($0) }
                .sorted { (all[$0].rank.rawValue, $0) < (all[$1].rank.rawValue, $1) }
            shown = (nearest + ranked.prefix(Surroundings.maxTexts - nearest.count - name.count) + name).map { all[$0] }
        }
        return Surroundings(
            shown.map(\.text), hiddenValues: Set(shown.indices.filter { shown[$0].isHidden }),
            leftOut: (answer?["unsaid"]?.int ?? 0) + unsaid + silent + all.count - shown.count
        ).including(all.map(\.text)).including(others).including([answer?["states"]?.string ?? ""])
    }
}
