import SeatCore

/// One text that the prompt could show.
private struct Candidate {
    let index: Int
    /// Nil for a field of which nothing may be said.
    let text: String?
    var isField = false
    var isHidden = false
    /// What has a number comes first, because it can be the amount, and an empty field last.
    var rank = 1
    /// Its label names an amount, and it has a value that is shown.
    var isAmount = false
}

/// What the prompt shows around the target. A field is one text, "Amount: 50000", so that no field takes the place of
/// another one, and what finds no place is counted.
///
/// The value of a field is shown in a row of a list outside of web content, where it names the item, and beside a target
/// that sends something. Anywhere else only its label is. Never shown is the value of a field that is or may be secret.
///
/// An amount that stands outside of the group of the target is not shown.
extension TreeOutline {
    /// Of a longer label only the start is told with a value, which would find no place in a line otherwise.
    private static let longestLabel = 16

    func shown(around target: Int, isOutsideOfWeb: Bool, values: Bool) -> Surroundings {
        // Groups that only look alike count as items elsewhere, but two parts of a form do too.
        let row = isOutsideOfWeb ? row(of: target) : nil
        let item = Set(row.map(subtree) ?? [])
        func tells(_ index: Int) -> Bool { !told(index).isEmpty || isInput(index) && ownLabel(index) != nil }
        guard let found = near(target, where: tells, including: { isInput($0) && nodes[$0].content.isSecure }) else { return .unknown }

        // A field can have its value inside as a text once more.
        let elements = found.filter { !isInsideInput($0) }
        var labels: Set<Int> = []
        let fields = Dictionary(uniqueKeysWithValues: elements.filter(isInput).map { index in
            (index, candidate(index, showsValue: values || item.contains(index), labels: &labels))
        })
        let all = elements.flatMap { index -> [Candidate] in
            if let field = fields[index] { return [field] }
            guard !labels.contains(index) else { return [] }
            return told(index).map { Candidate(index: index, text: $0, rank: values && Self.hasNumber($0) ? 0 : 1) }
        }
        let texts = all.filter { $0.text != nil }
        let chosen = choose(texts, around: target, row: row, showsValues: texts.contains { $0.isField && (values || item.contains($0.index)) })
        func missing(_ isCounted: (Candidate) -> Bool) -> Int { texts.filter(isCounted).count - chosen.filter(isCounted).count }
        var leftOut = all.count - texts.count + missing(\.isField) + (values ? missing { !$0.isField } : 0)
        if chosen.isEmpty, leftOut == 0 { leftOut = countOfOthers(than: target) }
        return Surroundings(chosen.map { $0.text ?? "" }, hiddenValues: Set(chosen.indices.filter { chosen[$0].isHidden }), leftOut: leftOut)
    }

    /// Nearest first when there is a place for each. Otherwise fields with a value come before other texts, and the name
    /// of the item, which often is its first text, keeps the last place. A field with an amount that has no place then takes
    /// that of the last other field, and never that of a text.
    /// The first field of the dialog, of the item and of whatever else is around the target stays, since it can be the name.
    private func choose(_ texts: [Candidate], around target: Int, row: Int?, showsValues: Bool) -> [Candidate] {
        let most = Surroundings.maxTexts
        guard texts.count > most else { return texts }
        let order = Dictionary(uniqueKeysWithValues: subtree(of: 0).enumerated().map { ($1, $0) })
        var ranked = Array(texts.indices)
        if showsValues {
            func key(_ place: Int) -> (Int, Int, Int) {
                let text = texts[place]
                return text.isField ? (0, text.rank, order[text.index]!) : (1, text.rank, place)
            }
            ranked.sort { key($0) < key($1) }
        }
        let first = showsValues && row == nil ? nil : texts.map(\.index).min { order[$0]! < order[$1]! }
        let name = first.flatMap { first in texts.lastIndex { $0.index == first } }
        var chosen = Array(ranked.prefix(most))
        if let name, !chosen.contains(name) { chosen[most - 1] = name }

        let fields = texts.indices.filter { texts[$0].isField }.sorted { order[texts[$0].index]! < order[texts[$1].index]! }
        var names: Set<Int> = [], next = nodes[target].parent
        while let group = next {
            let inside = Set(subtree(of: group))
            if let first = fields.first(where: { inside.contains(texts[$0].index) }) { names.insert(first) }
            next = nodes[group].parent
        }
        for amount in fields where texts[amount].isAmount && !chosen.contains(amount) {
            guard let last = chosen.lastIndex(where: { texts[$0].isField && !texts[$0].isAmount && !names.contains($0) }) else { break }
            chosen[last] = amount
        }
        return chosen.map { texts[$0] }
    }

    /// Without a label of its own a field takes the text directly before it, and that text is not told a second time.
    private func candidate(_ index: Int, showsValue: Bool, labels: inout Set<Int>) -> Candidate {
        let own = ownLabel(index), before = own == nil ? textBefore(index) : nil
        let label = own ?? before.flatMap { Self.withoutColon(told($0).joined(separator: " ")) }
        let isSecret = nodes[index].content.isSecure || label.map(SecretWords.areIn) == true || own == nil && isBesideSecretWord(index)
        guard !isSecret else {
            if let before { labels.insert(before) }
            return Candidate(index: index, text: label, isField: true, isHidden: true)
        }
        guard let value = told(index).first, showsValue else {
            if let before { labels.insert(before) }
            return Candidate(index: index, text: label, isField: true, rank: 2)
        }
        let start = label.map { WholeNumbers.cut($0, to: Self.longestLabel) }
        // A sentence that was cut is told in full as well.
        if let before, start == label { labels.insert(before) }
        return Candidate(
            index: index, text: start.map { "\($0): \(value)" } ?? value, isField: true, rank: Self.hasNumber(value) ? 0 : 1,
            isAmount: label.map(AmountWords.areIn) == true)
    }

    private func isInput(_ index: Int) -> Bool { isField[index] || nodes[index].content.isSecure }

    private func isInsideInput(_ index: Int) -> Bool {
        var next = nodes[index].parent
        while let parent = next {
            if isInput(parent) { return true }
            next = nodes[parent].parent
        }
        return false
    }

    private func ownLabel(_ index: Int) -> String? { nodes[index].content.label.flatMap(Self.withoutColon) }

    private static func withoutColon(_ label: String) -> String? {
        var label = label.precomposedStringWithCanonicalMapping[...]
        while let last = label.last, last.isWhitespace || last == ":" || last == "\u{FF1A}" { label.removeLast() }
        return label.allSatisfy(\.isWhitespace) ? nil : String(label.drop(while: \.isWhitespace))
    }

    private static func hasNumber(_ text: String) -> Bool { text.unicodeScalars.contains { $0.properties.generalCategory == .decimalNumber } }

    /// In the same group, and never what stands before another field or in one.
    private func textBefore(_ index: Int) -> Int? {
        guard let parent = nodes[index].parent, let place = children[parent].firstIndex(of: index), place > 0 else { return nil }
        let before = children[parent][place - 1]
        return nodes[before].content.role == "AXStaticText" && !told(before).isEmpty ? before : nil
    }

    /// Whether another text in its row says what a field without a label holds. A page has rows too.
    private func isBesideSecretWord(_ index: Int) -> Bool {
        guard let row = row(of: index) else { return false }
        return subtree(of: row).contains { $0 != index && !isInsideInput($0) && told($0).contains(where: SecretWords.areIn) }
    }

    /// The row around the element, and without one its cell or what is directly in a list.
    private func row(of index: Int) -> Int? {
        var found: Int?, next: Int? = index
        while let element = next {
            if isRow[element] {
                found = element
                if nodes[element].content.role != "AXCell" { break }
            }
            next = nodes[element].parent
        }
        return found
    }

    /// Texts and named fields anywhere else in the window. Not all of them may have been read.
    private func countOfOthers(than target: Int) -> Int {
        let own = Set(subtree(of: target))
        let count = nodes.indices.dropFirst().filter { index in
            !own.contains(index) && (hasText(index) || isInput(index) && ownLabel(index) != nil)
        }.count
        return tree.end == .complete ? count : max(count, 1)
    }
}
