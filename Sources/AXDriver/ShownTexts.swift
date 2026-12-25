import SeatCore

/// One text that the prompt could show.
private struct Candidate {
    let index: Int
    /// Nil for a field of which nothing may be said.
    let text: String?
    /// The text that its label comes from.
    var before: Int?
    var isField = false
    var isHidden = false
    /// What has a number comes first, because it can be the amount, and an empty field last.
    var rank = 1
    /// Its label names an amount, and it has a value that is shown.
    var isAmount = false
    var isPopUp = false
}

/// What the prompt shows, and the elements that it comes from. The last look before the action reads these again, so that
/// nothing can be shown that is not compared.
struct Shown {
    let surroundings: Surroundings
    let elements: [Int]
}

/// What the prompt shows around the target. A field is one text, "Amount: 50000", so that no field takes the place of
/// another one, and what finds no place is counted.
///
/// The value of a field is shown in a row of a list outside of web content, where it names the item, and beside a target
/// that sends something. Anywhere else only its label is. Never shown is the value of a field that is or may be secret.
///
/// An amount that stands outside of the group of the target is not shown, only counted. A pop-up button in that group is told like a field
/// where a place is left, and otherwise counted.
extension TreeOutline {
    /// Of a longer label only the start is told with a value, which would find no place in a line otherwise.
    private static let longestLabel = 16

    /// Without and with values. The driver does not know which of them the prompt shows, so it compares both.
    func shown(around target: Int, isOutsideOfWeb: Bool) -> [Shown] {
        [false, true].map { shown(around: target, isOutsideOfWeb: isOutsideOfWeb, values: $0) }
    }

    func shown(around target: Int, isOutsideOfWeb: Bool, values: Bool) -> Shown {
        // Groups that only look alike count as items elsewhere, but two parts of a form do too.
        let row = isOutsideOfWeb ? row(of: target) : nil
        let item = Set(row.map(subtree) ?? [])
        func tells(_ index: Int) -> Bool { !told(index).isEmpty || isInput(index) && ownLabel(index) != nil }
        guard let found = near(target, where: tells, including: { isInput($0) && nodes[$0].content.isSecure || isPopUp($0) }) else {
            return Shown(surroundings: .unknown, elements: [])
        }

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
        let group = ownGroup(of: target)
        let popUps = elements.filter(isPopUp).map { index in
            popUp(index, showsValue: item.contains(index) || values && nodes[index].parent == group)
        }
        let texts = (all + popUps).filter { $0.text != nil }
        let chosen = choose(texts, around: target, row: row, showsValues: all.contains { $0.text != nil && $0.isField && (values || item.contains($0.index)) })
        func missing(_ isCounted: (Candidate) -> Bool) -> Int { texts.filter(isCounted).count - chosen.filter(isCounted).count }
        var leftOut = all.count + popUps.count - texts.count + missing(\.isField) + (values ? missing { !$0.isField } : 0)
        leftOut += amountsOutside(of: found, than: target, isInRow: row != nil)
        if chosen.isEmpty, leftOut == 0 { leftOut = countOfOthers(than: target) }
        return Shown(
            surroundings: Surroundings(
                chosen.map { $0.text ?? "" }, hiddenValues: Set(chosen.indices.filter { chosen[$0].isHidden }), leftOut: leftOut),
            elements: chosen.flatMap { [$0.index, $0.before].compactMap(\.self) }
        )
    }

    /// Nearest first when there is a place for each. Otherwise fields with a value come before other texts, and the name
    /// of the item, which often is its first text, keeps the last place. When no amount has a place, the first one takes
    /// that of the field that stands last in the window, and never that of a text.
    /// A second amount gives way to a field that is none, shows its value and stands before the amount, since one amount is
    /// enough and the recipient matters too. Never to a field that shows nothing: the person would read another amount.
    /// The first field of the dialog, of the item and of whatever else is around the target stays, since it can be the name.
    private func choose(_ texts: [Candidate], around target: Int, row: Int?, showsValues: Bool) -> [Candidate] {
        // Pop-up buttons are the last ones, and only what is left is theirs.
        let plain = texts.prefix { !$0.isPopUp }.indices
        let most = Surroundings.maxTexts
        guard texts.count > most else { return texts }
        let order = Dictionary(uniqueKeysWithValues: subtree(of: 0).enumerated().map { ($1, $0) })
        var ranked = Array(plain)
        if showsValues, plain.count > most {
            func key(_ place: Int) -> (Int, Int, Int) {
                let text = texts[place]
                return text.isField ? (0, text.rank, order[text.index]!) : (1, text.rank, place)
            }
            ranked.sort { key($0) < key($1) }
        }
        let first = plain.count <= most || showsValues && row == nil ? nil : texts[plain].map(\.index).min { order[$0]! < order[$1]! }
        let name = first.flatMap { first in texts.lastIndex { $0.index == first } }
        var chosen = Array(ranked.prefix(most))
        if let name, !chosen.contains(name) { chosen[most - 1] = name }

        let fields = texts.indices.filter { texts[$0].isField }.sorted { order[texts[$0].index]! < order[texts[$1].index]! }
        var names: Set<Int> = [], next = nodes[target].parent
        while let group = next {
            let inside = Set(subtree(of: group))
            if let first = fields.first(where: { !texts[$0].isPopUp && inside.contains(texts[$0].index) }) { names.insert(first) }
            next = nodes[group].parent
        }
        // One amount is enough: a second one gives way to a field before it, such as the recipient, whose value is shown.
        var spare = ranked.filter { !chosen.contains($0) && texts[$0].isField && !texts[$0].isAmount && !texts[$0].isHidden && texts[$0].rank < 2 }
        for place in chosen.indices.reversed() where texts[chosen[place]].isAmount && !names.contains(chosen[place]) {
            guard chosen.count(where: { texts[$0].isAmount }) > 1 else { break }
            let amount = order[texts[chosen[place]].index]!
            guard let other = spare.firstIndex(where: { order[texts[$0].index]! < amount }) else { continue }
            chosen[place] = spare.remove(at: other)
        }
        if !chosen.contains(where: { texts[$0].isAmount }), let amount = fields.first(where: { texts[$0].isAmount }) {
            if chosen.count < most {
                chosen.append(amount)
            } else if let last = fields.last(where: { chosen.contains($0) && !names.contains($0) }), let place = chosen.firstIndex(of: last) {
                chosen[place] = amount
            }
        }
        chosen += texts.indices.filter { texts[$0].isPopUp && !chosen.contains($0) }.prefix(most - chosen.count)
        return chosen.map { texts[$0] }
    }

    /// Without a label of its own a field takes the text directly before it, and that text is not told a second time.
    private func candidate(_ index: Int, showsValue: Bool, labels: inout Set<Int>) -> Candidate {
        let own = ownLabel(index), before = own == nil ? textBefore(index) : nil, label = labelText(of: index)
        let isSecret = nodes[index].content.isSecure || label.map(SecretWords.areIn) == true || own == nil && isBesideSecretWord(index)
        guard !isSecret else {
            if let before { labels.insert(before) }
            return Candidate(index: index, text: label, before: before, isField: true, isHidden: true)
        }
        guard let value = told(index).first, showsValue else {
            if let before { labels.insert(before) }
            return Candidate(index: index, text: label, before: before, isField: true, rank: 2)
        }
        let start = label.map { WholeNumbers.cut($0, to: Self.longestLabel) }
        // A sentence that was cut is told in full as well.
        if let before, start == label { labels.insert(before) }
        return Candidate(
            index: index, text: start.map { "\($0): \(value)" } ?? value, before: before, isField: true, rank: Self.hasNumber(value) ? 0 : 1,
            isAmount: label.map(AmountWords.areIn) == true)
    }

    /// It takes no text away, because that has to stay when the button finds no place. Without a label nobody knows what is set.
    private func popUp(_ index: Int, showsValue: Bool) -> Candidate {
        let before = ownLabel(index) == nil ? textBefore(index) : nil, label = labelText(of: index)
        guard showsValue, let label, !SecretWords.areIn(label), let value = nodes[index].content.value?.string else {
            return Candidate(index: index, text: nil, isField: true, isPopUp: true)
        }
        return Candidate(
            index: index, text: "\(WholeNumbers.cut(label, to: Self.longestLabel)): \(value)", before: before, isField: true,
            isAmount: AmountWords.areIn(label), isPopUp: true)
    }

    func isPopUp(_ index: Int) -> Bool {
        nodes[index].content.role == "AXPopUpButton" && nodes[index].content.value?.string.contains { !$0.isWhitespace } == true
    }

    /// The closest element around the target that has anything else to tell.
    private func ownGroup(of target: Int) -> Int? {
        var child = target
        while let parent = nodes[child].parent {
            let known = Set(subtree(of: child))
            if subtree(of: parent).contains(where: { !known.contains($0) && (!told($0).isEmpty || isInput($0) || isPopUp($0)) }) { return parent }
            child = parent
        }
        return nil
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

    /// Its own label, or the text directly before it.
    private func labelText(of index: Int) -> String? {
        ownLabel(index) ?? textBefore(index).flatMap { Self.withoutColon(told($0).joined(separator: " ")) }
    }

    /// Fields and pop-up buttons elsewhere in the window that name an amount. They are not shown, but they are counted. Not
    /// counted are one whose label is shown, and, beside a button in a row, those in other rows: they are about other items.
    private func amountsOutside(of found: [Int], than target: Int, isInRow: Bool) -> Int {
        let inside = Set(found).union(subtree(of: target))
        return nodes.indices.dropFirst().filter { index in
            !inside.contains(index) && !isInsideInput(index) && (isInput(index) || isPopUp(index))
                && !(ownLabel(index) == nil && textBefore(index).map(inside.contains) == true)
                && !(isInRow && row(of: index) != nil) && labelText(of: index).map(AmountWords.areIn) == true
        }.count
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
