import SeatCore
@testable import AXDriver

/// How the texts were chosen before an amount went first. Only a measure for `ShownNamesTests`: do not change it.
private struct OldCandidate {
    let index: Int
    let text: String?
    var isField = false
    var isHidden = false
    var rank = 1
}

extension TreeOutline {
    private static let longestLabel = 16

    func oldShown(around target: Int, isOutsideOfWeb: Bool, values: Bool) -> Surroundings {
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
        let all = elements.flatMap { index -> [OldCandidate] in
            if let field = fields[index] { return [field] }
            guard !labels.contains(index) else { return [] }
            return told(index).map { OldCandidate(index: index, text: $0, rank: values && Self.hasNumber($0) ? 0 : 1) }
        }
        let texts = all.filter { $0.text != nil }
        let chosen = choose(texts, row: row, showsValues: texts.contains { $0.isField && (values || item.contains($0.index)) })
        func missing(_ isCounted: (OldCandidate) -> Bool) -> Int { texts.filter(isCounted).count - chosen.filter(isCounted).count }
        var leftOut = all.count - texts.count + missing(\.isField) + (values ? missing { !$0.isField } : 0)
        if chosen.isEmpty, leftOut == 0 { leftOut = countOfOthers(than: target) }
        return Surroundings(chosen.map { $0.text ?? "" }, hiddenValues: Set(chosen.indices.filter { chosen[$0].isHidden }), leftOut: leftOut)
    }

    private func choose(_ texts: [OldCandidate], row: Int?, showsValues: Bool) -> [OldCandidate] {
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
        let chosen = ranked.prefix(most)
        guard let name, !chosen.contains(name) else { return chosen.map { texts[$0] } }
        return (chosen.dropLast() + [name]).map { texts[$0] }
    }

    private func candidate(_ index: Int, showsValue: Bool, labels: inout Set<Int>) -> OldCandidate {
        let own = ownLabel(index), before = own == nil ? textBefore(index) : nil
        let label = own ?? before.flatMap { Self.withoutColon(told($0).joined(separator: " ")) }
        let isSecret = nodes[index].content.isSecure || label.map(SecretWords.areIn) == true || own == nil && isBesideSecretWord(index)
        guard !isSecret else {
            if let before { labels.insert(before) }
            return OldCandidate(index: index, text: label, isField: true, isHidden: true)
        }
        guard let value = told(index).first, showsValue else {
            if let before { labels.insert(before) }
            return OldCandidate(index: index, text: label, isField: true, rank: 2)
        }
        let start = label.map { $0.unicodeScalars.count > Self.longestLabel ? "\(String($0.unicodeScalars.prefix(Self.longestLabel - 1)))\u{2026}" : $0 }
        // A sentence that was cut is told in full as well.
        if let before, start == label { labels.insert(before) }
        return OldCandidate(index: index, text: start.map { "\($0): \(value)" } ?? value, isField: true, rank: Self.hasNumber(value) ? 0 : 1)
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

    private func textBefore(_ index: Int) -> Int? {
        guard let parent = nodes[index].parent, let place = children[parent].firstIndex(of: index), place > 0 else { return nil }
        let before = children[parent][place - 1]
        return nodes[before].content.role == "AXStaticText" && !told(before).isEmpty ? before : nil
    }

    private func isBesideSecretWord(_ index: Int) -> Bool {
        guard let row = row(of: index) else { return false }
        return subtree(of: row).contains { $0 != index && !isInsideInput($0) && told($0).contains(where: SecretWords.areIn) }
    }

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

    private func countOfOthers(than target: Int) -> Int {
        let own = Set(subtree(of: target))
        let count = nodes.indices.dropFirst().filter { index in
            !own.contains(index) && (hasText(index) || isInput(index) && ownLabel(index) != nil)
        }.count
        return tree.end == .complete ? count : max(count, 1)
    }
}
