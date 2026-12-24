import SystemKit

/// What tells the human which one of several like elements this is. A list may reuse the elements of
/// a row for other content, and then nothing but this shows that the target is another one.
struct Surroundings: Hashable, Sendable {
    /// Index in the path of the list item around the target, or of the target when it is in no list.
    let container: Int
    /// The texts inside the container in reading order, without those of the target element itself.
    /// Nil when they say nothing about the target.
    let texts: [String]?
    /// The places among their siblings of everything from the container down to the target. Empty when
    /// the target is in no list.
    let places: [Int]
    /// False when not everything was read, or when nothing tells the target from one that looks the
    /// same. Such a target is never the same as before.
    let isKnown: Bool
}

/// A tree with its elements by parent.
struct TreeOutline {
    private static let rowRoles: Set<String> = ["AXRow", "AXCell"]
    /// Too much changes inside them to say anything about them.
    private static let largeRoles: Set<String> = [
        "AXWindow", "AXSheet", "AXScrollArea", "AXWebArea", "AXTable", "AXOutline", "AXList", "AXBrowser",
    ]

    private let nodes: [Node]
    private let children: [[Int]]

    init(_ tree: WindowTree) {
        nodes = tree.nodes
        children = tree.childIndices
    }

    /// An element is in a list when it is in a row or cell, when an element around it has a sibling of
    /// the same role, or when a sibling has its role and label. The innermost of these that shows
    /// other text than the target counts.
    func surroundings(of target: Int) -> Surroundings {
        let path = indices(to: target)
        let last = path.count - 1
        let content = nodes[target].content
        if last == 0 || Self.largeRoles.contains(content.role) {
            return Surroundings(container: last, texts: nil, places: [], isKnown: true)
        }
        let inside = Set(subtree(of: target))
        func isTold(_ level: Int) -> Bool { subtree(of: path[level]).contains { !inside.contains($0) && !texts(of: $0).isEmpty } }
        func inList(_ level: Int, isKnown: Bool = true) -> Surroundings {
            Surroundings(
                container: level, texts: texts(in: path[level], without: nodes[target].element),
                places: path[level...].map(place), isKnown: isKnown && isWhole(path[level]))
        }

        if Self.rowRoles.contains(content.role), inside.contains(where: { $0 != target && !texts(of: $0).isEmpty }) {
            return inList(last)
        }
        var innermost: Int?
        for level in (0..<last).reversed() where isItem(path[level]) || (level == last - 1 && hasTwin(target, among: children[path[level]])) {
            if isTold(level) { return inList(level) }
            innermost = innermost ?? level
        }
        if let innermost { return inList(innermost, isKnown: !hasTwin(target, among: Array(nodes.indices))) }
        let isField = AccessibilityDriver.textRoles.contains(content.role)
        return Surroundings(
            container: last, texts: isField ? nil : texts(in: target, without: nodes[target].element), places: [],
            isKnown: isWhole(target))
    }

    func texts(in container: Int, without target: AXElement) -> [String] {
        subtree(of: container).filter { nodes[$0].element != target }.flatMap(texts)
    }

    private func texts(of index: Int) -> [String] {
        let content = nodes[index].content
        guard case .text(let value)? = content.value else { return [content.label].compactMap { $0 } }
        return [content.label, value].compactMap { $0 }.filter { !$0.isEmpty }
    }

    private func isItem(_ index: Int) -> Bool {
        guard let parent = nodes[index].parent else { return false }
        let role = nodes[index].content.role
        return Self.rowRoles.contains(role) || children[parent].contains { $0 != index && nodes[$0].content.role == role }
    }

    private func hasTwin(_ target: Int, among others: [Int]) -> Bool {
        let content = nodes[target].content
        return others.contains { $0 != target && nodes[$0].content.role == content.role && nodes[$0].content.label == content.label }
    }

    private func isWhole(_ index: Int) -> Bool { subtree(of: index).allSatisfy { nodes[$0].isWhole } }

    private func place(_ index: Int) -> Int { nodes[index].parent.flatMap { children[$0].firstIndex(of: index) } ?? 0 }

    private func indices(to index: Int) -> [Int] {
        Array(sequence(first: index) { nodes[$0].parent }).reversed()
    }

    private func subtree(of index: Int) -> [Int] {
        var order: [Int] = []
        var stack = [index]
        while let next = stack.popLast() {
            order.append(next)
            stack.append(contentsOf: children[next].reversed())
        }
        return order
    }
}
