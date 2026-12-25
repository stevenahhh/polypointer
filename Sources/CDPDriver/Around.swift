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
        let secret = Set((answer?["secret"]?.array ?? []).compactMap(\.int)), words = answer?["fieldWords"]?.array ?? []
        let shown = Self.standing(texts.enumerated().map { place, text in
            // The name of a field alone does not say that it holds something secret, so it is said beside it.
            let isHidden = secret.contains(place) || (words.indices.contains(place) && words[place].string.map(SecretWords.areIn) == true)
            return Text(text: text, isHidden: isHidden)
        }, for: answer)
        let isNamed = inItem == .no || given.isEmpty || shown.texts?.isEmpty == false
        surroundings = texts.count == given.count && isNamed ? shown : .unknown
    }

    /// The same with the values of the fields there, for the prompt alone. Nil without such a field. A field is one text,
    /// "Amount: 50000". What has a number comes first when there is no place for all, because it can be the amount.
    static func withValues(_ answer: JSONValue) -> Surroundings? {
        guard let entries = answer["valued"]?.array else { return nil }
        let texts = entries.map { entry -> Text in
            guard let words = entry["words"]?.string else { return Text(text: entry.string ?? "", rank: hasNumber(entry.string ?? "") ? 3 : 4) }
            let label = entry["label"]?.string ?? "", value = entry["value"]?.string ?? ""
            guard entry["secret"]?.bool != true, !SecretWords.areIn(words) else { return Text(text: label, isHidden: true, rank: 1) }
            guard !value.isEmpty else { return Text(text: label, rank: 2) }
            // Of a longer label only the start is told, or the value would find no place in the line.
            let start = label.count > longestLabel ? label.prefix(longestLabel - 1) + "\u{2026}" : label[...]
            return Text(text: start.isEmpty ? value : "\(start): \(value)", rank: hasNumber(value) ? 0 : 1)
        }
        let ranked = texts.count > Surroundings.maxTexts
            ? texts.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element) : texts
        return standing(ranked, for: answer)
    }

    private static let longestLabel = 16

    private struct Text {
        let text: String
        var isHidden = false
        /// Fields before other texts, and a number before anything else.
        var rank = 0
    }

    private static func hasNumber(_ text: String) -> Bool { text.unicodeScalars.contains { $0.properties.generalCategory == .decimalNumber } }

    /// The names of the other controls are shown only when there is no text. They and the changes of what can be set
    /// always stand behind the texts. What finds no place is counted, and so is a field of which nothing can be said.
    private static func standing(_ all: [Text], for answer: JSONValue?) -> Surroundings {
        let others = (answer?["rest"]?.array ?? []).compactMap(\.string).filter { !Surroundings.changesByItself($0) }
        let steady = all.filter { !Surroundings.changesByItself($0.text) && !($0.text.isEmpty && !$0.isHidden) }
        let texts = steady.isEmpty ? others.map { Text(text: $0) } : steady
        let unsaid = answer?["unsaid"]?.int ?? 0
        return Surroundings(
            texts.map(\.text), hiddenValues: Set(texts.indices.filter { texts[$0].isHidden }),
            leftOut: unsaid + max(texts.count - Surroundings.maxTexts, 0)
        ).including(others).including([answer?["states"]?.string ?? ""])
    }
}
