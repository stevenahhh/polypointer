import SystemKit

/// What tells the human which row of a list this is. A list may reuse the elements of a row for other
/// content, and then nothing but this shows that the target is another one.
struct Surroundings: Hashable, Sendable {
    enum Certainty: Hashable, Sendable {
        case known
        /// Not everything was read. Another look may tell.
        case unread
        /// Nothing tells the target from another element. Another look does not help.
        case indistinct
    }

    /// One of several rows in view with the same texts.
    struct Twin: Hashable, Sendable {
        /// Among all siblings.
        let place: Int
        /// Among the rows with these texts.
        let order: Int
        let count: Int
    }

    /// The texts of the row around the target, and the names inside the target.
    let texts: [String]
    let twin: Twin?
    let certainty: Certainty
}

/// The row around an element, or else what directly contains it, as far as it is not a whole window,
/// page or list. A change in it can be the effect of an action on the element.
struct Vicinity: Hashable, Sendable {
    let parent: AXElement
    let members: [AXElement]
    let contents: [NodeContent]
}

/// The windows of the app, and the sheets and menus in the leased one.
struct Openings: Hashable, Sendable {
    let elements: Set<AXElement>
    /// Without it only what is directly in the window counts.
    let isComplete: Bool
}

/// A tree with its elements by parent, and the rows of its lists.
///
/// Controls never name a row: the text of a button is the same in every row, and what a field
/// contains was typed into it. A link can do both, so it names a row only together with the rest.
final class TreeOutline {
    private static let controlRoles = AccessibilityDriver.textRoles.union([
        "AXSecureTextField", "AXButton", "AXCheckBox", "AXRadioButton", "AXSwitch", "AXPopUpButton", "AXMenuButton",
        "AXSlider", "AXIncrementor", "AXDisclosureTriangle", "AXColorWell", "AXScrollBar", "AXMenu", "AXMenuItem",
    ])
    /// Elements that are rows without saying so, when they are among others of their kind or in a list.
    private static let itemRoles: Set<String> = ["AXGroup", "AXLayoutItem"]
    private static let listRoles: Set<String> = ["AXList", "AXTable", "AXOutline", "AXGrid", "AXBrowser"]
    private static let largeRoles = listRoles.union(["AXWindow", "AXSheet", "AXWebArea", "AXScrollArea", "AXSplitGroup", "AXTabGroup"])
    private static let openingRoles: Set<String> = ["AXSheet", "AXDrawer", "AXPopover", "AXMenu"]

    private struct Row {
        /// The elements that make up the row, and the text of which tells it from others.
        let members: [Int]
        let texts: [String]
        let twin: Surroundings.Twin?
    }

    private struct Kind: Hashable {
        let role: String
        let depth: Int?
    }

    private struct Name: Hashable {
        let role: String
        let text: String
    }

    let tree: WindowTree
    private let nodes: [Node]
    private let children: [[Int]]
    private lazy var names: [String] = nodes.indices.map(name)
    private lazy var namesakes = Dictionary(grouping: nodes.indices) { Name(role: nodes[$0].content.role, text: names[$0]) }
    private var rowsByTexts: [Kind: [[String]: [Int]]] = [:]

    init(_ tree: WindowTree) {
        self.tree = tree
        nodes = tree.nodes
        children = tree.childIndices
    }

    func surroundings(of target: Int) -> Surroundings {
        let inner = innerTexts(of: target)
        func result(_ row: Row?, _ certainty: Surroundings.Certainty) -> Surroundings {
            Surroundings(texts: (row?.texts ?? []) + inner, twin: row?.twin, certainty: certainty)
        }
        let (row, isInList) = row(around: target)
        let isNamed = !names[target].isEmpty
        let others = namesakes[Name(role: nodes[target].content.role, text: names[target])]!.filter { $0 != target }
        guard let row else {
            return result(nil, !others.isEmpty && (isInList || !isNamed) ? .indistinct : .known)
        }
        let parts = row.members.flatMap(subtree)
        guard tree.end != .time, parts.allSatisfy({ nodes[$0].isWhole && nodes[$0].content.unread.isDisjoint(with: [.label, .value]) }) else {
            return result(row, .unread)
        }
        if row.texts.isEmpty {
            // What a field contains may be the name of the row, but it does not say so.
            let hasFilledField = parts.contains { $0 != target && isFilledField($0) }
            return result(row, others.isEmpty && !hasFilledField ? .known : .indistinct)
        }
        return result(row, !isNamed && others.contains(where: parts.contains) ? .indistinct : .known)
    }

    /// The other elements whose texts `surroundings` compares.
    func nodes(telling target: Int) -> [Node] {
        let inRow = row(around: target).row.map { textNodes(in: $0.members, withLinks: true) } ?? []
        return (inRow + innerTextNodes(of: target)).filter { $0 != target }.map { nodes[$0] }
    }

    // MARK: - Effects

    /// Nil when not all of it was read.
    func vicinity(of target: Int) -> Vicinity? {
        guard let parent = nodes[target].parent else { return nil }
        var members = [target]
        if let row = row(around: target).row {
            members = row.members
        } else if parent != 0, !Self.largeRoles.contains(nodes[parent].content.role) {
            members = [parent]
        }
        guard let first = members.first, let around = nodes[first].parent else { return nil }
        let elements = members.map { nodes[$0].element }
        return contents(of: elements, in: nodes[around].element).map {
            Vicinity(parent: nodes[around].element, members: elements, contents: $0)
        }
    }

    /// A member that is gone has no content. Nil when it is not known whether one is gone.
    func contents(of members: [AXElement], in parent: AXElement) -> [NodeContent]? {
        guard tree.end != .time, let parent = index(of: parent), nodes[parent].isWhole else { return nil }
        let present = members.compactMap { member in children[parent].first { nodes[$0].element == member } }.flatMap(subtree)
        return present.allSatisfy { nodes[$0].isWhole } ? present.map { nodes[$0].content } : nil
    }

    /// Nil when an element could not be read, because it may be one of them.
    func openings(windows: [AXElement]) -> Openings? {
        guard tree.end == .complete || tree.end == .size && nodes[0].isWhole else { return nil }
        let isComplete = tree.end == .complete
        let inside = nodes.filter { Self.openingRoles.contains($0.content.role) && (isComplete || $0.depth == 1) }
        return Openings(elements: Set(windows + inside.map(\.element)), isComplete: isComplete)
    }

    // MARK: - Rows

    /// The row the target is in. Without one, what is between two elements that look like the target.
    /// Without that, the innermost item that no other item in the window has the texts of.
    private func row(around target: Int) -> (row: Row?, isInList: Bool) {
        let path = indices(to: target)
        if let row = path.last(where: { nodes[$0].content.role == "AXRow" }) {
            return (self.row(row, among: Kind(role: "AXRow", depth: nil)), true)
        }
        let flat = flatRow(around: target)
        if let flat, !flat.texts.isEmpty { return (flat, true) }

        let items = path.filter(isItem)
        func item(_ index: Int) -> Row { row(index, among: Kind(role: nodes[index].content.role, depth: nodes[index].depth)) }
        let named = items.reversed().filter { !texts(in: [$0], withLinks: false).isEmpty }.map(item)
        if let row = named.first(where: { $0.twin == nil }) ?? named.first { return (row, true) }
        let other = items.first { !texts(in: [$0], withLinks: true).isEmpty } ?? items.last { nodes[$0].content.role == "AXCell" }
        return (other.map(item), flat != nil || !items.isEmpty)
    }

    private func row(_ index: Int, among kind: Kind) -> Row {
        let texts = texts(in: [index], withLinks: true)
        let twins = rows(of: kind)[texts] ?? []
        let twin = twins.count < 2 ? nil : Surroundings.Twin(place: place(of: index), order: twins.firstIndex(of: index)!, count: twins.count)
        return Row(members: [index], texts: texts, twin: twin)
    }

    private func rows(of kind: Kind) -> [[String]: [Int]] {
        if let known = rowsByTexts[kind] { return known }
        let rows = nodes.indices.filter { nodes[$0].content.role == kind.role && (kind.depth == nil || nodes[$0].depth == kind.depth) }
        let grouped = Dictionary(grouping: rows) { texts(in: [$0], withLinks: true) }
        rowsByTexts[kind] = grouped
        return grouped
    }

    /// For a list that has its texts and buttons side by side. Whether the text comes before or after
    /// its button is not known, so both sides belong to the row.
    private func flatRow(around target: Int) -> Row? {
        guard let parent = nodes[target].parent else { return nil }
        let siblings = children[parent]
        let alike = siblings.indices.filter { isAlike(siblings[$0], target) }
        guard alike.count > 1 else { return nil }
        func members(_ order: Int) -> [Int] {
            let start = order == 0 ? 0 : alike[order - 1] + 1
            let end = order == alike.count - 1 ? siblings.count : alike[order + 1]
            return Array(siblings[start..<end])
        }
        let order = alike.firstIndex { siblings[$0] == target }!
        let texts = texts(in: members(order), withLinks: true)
        let twins = alike.indices.filter { self.texts(in: members($0), withLinks: true) == texts }
        let twin = twins.count < 2 ? nil : Surroundings.Twin(place: alike[order], order: twins.firstIndex(of: order)!, count: twins.count)
        return Row(members: members(order), texts: texts, twin: twin)
    }

    private func isItem(_ index: Int) -> Bool {
        if nodes[index].content.role == "AXCell" { return true }
        guard let parent = nodes[index].parent, Self.itemRoles.contains(nodes[index].content.role) else { return false }
        return Self.listRoles.contains(nodes[parent].content.role)
            || children[parent].contains { $0 != index && nodes[$0].content.role == nodes[index].content.role }
    }

    // MARK: - Texts

    private func texts(in members: [Int], withLinks: Bool) -> [String] { textNodes(in: members, withLinks: withLinks).flatMap(texts) }

    private func textNodes(in members: [Int], withLinks: Bool) -> [Int] {
        subtree(of: members) { index in
            let role = nodes[index].content.role
            return !Self.controlRoles.contains(role) && (withLinks || role != "AXLink")
        }.filter { !texts(of: $0).isEmpty }
    }

    private func texts(of index: Int) -> [String] {
        let content = nodes[index].content
        let value: String? = switch content.value {
        case .text(let text): text
        case .number where content.role == "AXStaticText": content.value?.string
        default: nil
        }
        return [content.label, value].compactMap { $0 }.filter { !$0.isEmpty }
    }

    /// The names inside a control, such as the visible text of a button.
    private func innerTexts(of target: Int) -> [String] { innerTextNodes(of: target).flatMap(texts) }

    private func innerTextNodes(of target: Int) -> [Int] {
        let role = nodes[target].content.role
        guard Self.controlRoles.contains(role), !AccessibilityDriver.textRoles.contains(role) else { return [] }
        return subtree(of: target).dropFirst().filter { !texts(of: $0).isEmpty }
    }

    private func name(_ index: Int) -> String { nodes[index].content.label ?? innerTexts(of: index).joined(separator: " ") }

    private func isAlike(_ index: Int, _ other: Int) -> Bool {
        nodes[index].content.role == nodes[other].content.role && names[index] == names[other]
    }

    private func isFilledField(_ index: Int) -> Bool {
        AccessibilityDriver.textRoles.contains(nodes[index].content.role) && !texts(of: index).isEmpty
    }

    // MARK: - The tree

    func index(of element: AXElement) -> Int? { nodes.firstIndex { $0.element == element } }

    private func place(of index: Int) -> Int { nodes[index].parent.flatMap { children[$0].firstIndex(of: index) } ?? 0 }

    private func indices(to index: Int) -> [Int] { Array(sequence(first: index) { [nodes] in nodes[$0].parent }).reversed() }

    private func subtree(of index: Int) -> [Int] { subtree(of: [index]) { _ in true } }

    /// In reading order. What `includes` rejects is left out with everything inside it.
    private func subtree(of members: [Int], where includes: (Int) -> Bool) -> [Int] {
        var order: [Int] = []
        var stack = Array(members.reversed())
        while let next = stack.popLast() {
            guard includes(next) else { continue }
            order.append(next)
            stack.append(contentsOf: children[next].reversed())
        }
        return order
    }
}
