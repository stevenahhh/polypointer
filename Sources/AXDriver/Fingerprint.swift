import SeatCore
import SystemKit

/// What tells the person which item an element belongs to. A list may show another item in the same
/// elements, and then nothing but this shows that the target is another one.
///
/// Everything around the target that has a sibling of its kind may be an item: rows, cells, what is
/// directly in a list, and any other element with a sibling of the same role. The outermost one that
/// is a row or that has a sibling holding something like the target counts whole, with all texts and
/// field values in it, also when a list lies in between. The shape of a row is not guessed.
///
/// Any other element with a sibling of its role is only a pane, such as the one beside a sidebar. A
/// pane would end every reference with each new mail, so less of it counts: not what fields contain,
/// not the lists in it, and not its parts that hold something like the target, which are other items.
///
/// A list or a table counts whole only when a sibling of its role holds something like the target.
///
/// Given up are: an item without siblings of its shape when only a field or such a part names it. An
/// element without a sibling of its role, which says nowhere that it is an item, such as the only group
/// beside a list. A heading beside an item, which is not a part of it, such as the title above a group
/// or the section row above its rows. And scroll areas, split views, tab groups and web areas as items,
/// because two of them side by side usually are panes; whether something in one of these is in an item
/// is reported as unknown.
struct Fingerprint: Hashable, Sendable {
    enum Certainty: Hashable, Sendable {
        case known
        /// Not everything was read. Another look may tell.
        case unread
        /// Nothing tells the target from another element. Another look does not help.
        case indistinct
    }

    struct Text: Hashable, Sendable {
        /// What a control says never names an item. When it changes, the item may still be another one.
        /// A passing text changes by itself; see `PassingText`.
        enum Kind: Hashable, Sendable { case text, field, control, passing }

        let kind: Kind
        let text: String
    }

    /// Siblings with the same texts, by their places. `level` is an index in the path to the target.
    struct Twins: Hashable, Sendable {
        let level: Int
        let place: Int
        let places: [Int]
    }

    let texts: [Text]
    let twins: [Twins]
    let certainty: Certainty
}

/// An element to read again right before an action, with what it showed.
struct Reading: Sendable {
    let element: AXElement
    let texts: [Fingerprint.Text]
    let isInPane: Bool
    /// Nil when other children do not matter.
    let children: [AXElement]?
}

/// The item around an element, or else what directly contains it, as far as it is not a whole window,
/// page or list. A change in it can be the effect of an action on the element.
struct Vicinity: Hashable, Sendable {
    let parent: AXElement
    let member: AXElement
    let contents: [NodeContent]
}

/// The windows of the app, and the sheets and menus in the leased one.
struct Openings: Hashable, Sendable {
    let elements: Set<AXElement>
    /// Without it only what is directly in the window counts.
    let isComplete: Bool
}

/// A tree with its elements by parent.
final class TreeOutline {
    private static let controlRoles = AccessibilityDriver.textRoles.union([
        "AXSecureTextField", "AXButton", "AXCheckBox", "AXRadioButton", "AXSwitch", "AXPopUpButton", "AXMenuButton",
        "AXSlider", "AXIncrementor", "AXDisclosureTriangle", "AXColorWell", "AXScrollBar", "AXMenu", "AXMenuItem",
    ])
    private static let listRoles: Set<String> = ["AXList", "AXTable", "AXOutline", "AXGrid", "AXBrowser"]
    private static let containerRoles = listRoles.union(["AXWindow", "AXSheet", "AXWebArea", "AXScrollArea", "AXSplitGroup", "AXTabGroup"])
    private static let openingRoles: Set<String> = ["AXSheet", "AXDrawer", "AXPopover", "AXMenu"]

    /// What makes elements look alike: of a control its name, of anything else the texts that can name it.
    private struct Look: Hashable {
        let role: String
        let texts: [Fingerprint.Text]
    }

    /// Levels are indices in the path from the window to the target.
    private struct Scope {
        let path: [Int]
        /// The outermost level that counts, and the one from which on everything counts.
        let start: Int?
        let whole: Int?
    }

    private struct Part {
        let index: Int
        let isInPane: Bool
        var isOnPath = false
    }

    let tree: WindowTree
    private let nodes: [Node]
    private let children: [[Int]]
    /// Of each element with everything inside it.
    private var texts: [[Fingerprint.Text]]
    /// The texts that were left out.
    private var passing: [[Fingerprint.Text]]
    private var controls: [Set<Look>]
    private var isWhole: [Bool]
    private var parts: [Int: [Part]] = [:]
    private var looks: [Int: [Look: [Int]]] = [:]

    init(_ tree: WindowTree) {
        self.tree = tree
        nodes = tree.nodes
        children = tree.childIndices
        let all = nodes.map { Self.allTexts(of: $0.content) }
        texts = all.map { $0.filter { $0.kind != .passing } }
        passing = all.map { $0.filter { $0.kind == .passing } }
        controls = Array(repeating: [], count: nodes.count)
        isWhole = nodes.map(\.isWhole)
        // Children always come after their parent.
        for index in nodes.indices.reversed() {
            let content = nodes[index].content
            if !AccessibilityDriver.textRoles.contains(content.role) {
                texts[index] += children[index].flatMap { texts[$0] }
                passing[index] += children[index].flatMap { passing[$0] }
            }
            controls[index] = children[index].reduce(into: []) { $0.formUnion(controls[$1]) }
            isWhole[index] = isWhole[index] && children[index].allSatisfy { isWhole[$0] }
            if isControl(index) { controls[index].insert(look(index)) }
        }
    }

    /// Without what changes by itself.
    static func texts(of content: NodeContent, isInPane: Bool = false) -> [Fingerprint.Text] {
        allTexts(of: content, isInPane: isInPane).filter { $0.kind != .passing }
    }

    private static func allTexts(of content: NodeContent, isInPane: Bool = false) -> [Fingerprint.Text] {
        let isField = AccessibilityDriver.textRoles.contains(content.role)
        let value: String? = switch content.value {
        case .text(let text) where !(isField && isInPane): text
        case .number where content.role == "AXStaticText": content.value?.string
        default: nil
        }
        let kind: Fingerprint.Text.Kind = controlRoles.contains(content.role) ? .control : .text
        let valueKind = isField ? .field : PassingText.roles.contains(content.role) ? .passing : kind
        return [(kind, content.label), (valueKind, value)].compactMap { kind, text in
            guard let text, !text.isEmpty else { return nil }
            return Fingerprint.Text(kind: kind == .text && Surroundings.changesByItself(text) ? .passing : kind, text: text)
        }
    }

    /// Whether a target shows the same, apart from the value of a control.
    static func isSameText(_ now: NodeContent, _ before: NodeContent) -> Bool {
        controlRoles.contains(now.role) || !now.unread.contains(.value) && texts(of: now) == texts(of: before)
    }

    func fingerprint(of target: Int) -> Fingerprint {
        let scope = scope(of: target)
        let parts = parts(of: scope)
        let isShared = scope.start != nil && scope.start == scope.whole && !isField(target)
        let found = isShared ? texts[scope.path[scope.whole!]] : parts.flatMap { texts(of: $0, target: target) }
        return Fingerprint(texts: found, twins: twins(of: scope), certainty: certainty(of: scope, parts, found))
    }

    /// All that the fingerprint of the target comes from, except the target itself.
    func evidence(of target: Int, withTold: Bool) -> [Reading] {
        let scope = scope(of: target)
        func reading(_ part: Part) -> Reading {
            Reading(
                element: nodes[part.index].element, texts: texts(of: part, target: target), isInPane: part.isInPane,
                children: part.isInPane && part.isOnPath || isField(part.index) ? nil : children[part.index].map { nodes[$0].element })
        }
        let twins = twins(of: scope).flatMap { twins in
            let parent = scope.path[twins.level - 1]
            let others = twins.places.filter { $0 != twins.place }.flatMap { subtree(of: children[parent][$0]) }
            return [reading(Part(index: parent, isInPane: true))] + others.map { reading(Part(index: $0, isInPane: false)) }
        }
        let parts = parts(of: scope).filter { $0.index != target }
        let counted = Set(parts.filter { !$0.isInPane }.map(\.index) + [target])
        let told = (withTold ? telling(target) ?? [] : []).filter { !counted.contains($0) }.map { index in
            Reading(element: nodes[index].element, texts: Self.texts(of: nodes[index].content), isInPane: false, children: nil)
        }
        return twins + told + parts.map(reading)
    }

    // MARK: - What the person is told

    /// The texts that tell a person which item the target belongs to. With `withTold`, `evidence` has all of them.
    func surroundings(of target: Int) -> Surroundings {
        guard let found = telling(target) else { return .unknown }
        var texts = found.map { Self.texts(of: nodes[$0].content).filter { $0.kind != .control }.map(\.text) }
        // The last element can be the first of the item, whose text must not be cut off.
        if texts.joined().count > Surroundings.maxTexts, let last = texts.popLast()?.last {
            texts = [Array(texts.joined().prefix(Surroundings.maxTexts - 1)), [last]] + texts
        }
        return Surroundings(Array(texts.joined()))
    }

    /// The nearest elements with a text, but as the last one the first in the item, which often is its
    /// name: in the items of the target, and without an item in the closest element around it that shows
    /// one. Of a window or a list only what is directly beside the target counts then. The label of the
    /// target is not among them. Nil when something so near was not read.
    private func telling(_ target: Int) -> [Int]? {
        let scope = scope(of: target), path = scope.path
        let counted = Set(parts(of: scope).map(\.index))
        let own = isControl(target) || nodes[target].content.label != nil ? [] : subtree(of: target).dropFirst().filter(tells)
        var around: [Int] = []
        for level in path.indices.dropLast().reversed() {
            let siblings = children[path[level]], place = siblings.firstIndex(of: path[level + 1])!
            let isCounted = scope.start.map { level >= $0 } ?? false
            let isContainer = Self.containerRoles.contains(nodes[path[level]].content.role)
            guard isCounted || around.isEmpty && (own.isEmpty || scope.whole == nil) && (!isContainer || level == path.count - 2) else { break }
            let near = siblings.indices.filter { $0 != place }.sorted { (abs($0 - place), $0) < (abs($1 - place), $1) }
                .flatMap { subtree(of: siblings[$0]) } + (isContainer ? [] : [path[level]])
            let candidates = near.filter { isCounted ? counted.contains($0) : !isContainer || children[$0].isEmpty }
            guard tree.end != .time, candidates.allSatisfy({ index in
                (nodes[index].isWhole || index == path[level]) && nodes[index].content.unread.isDisjoint(with: [.label, .value])
            }) else { return nil }
            around += candidates.filter(tells)
        }
        let found = own + around, most = Surroundings.maxTexts
        guard found.count > most, let first = subtree(of: 0).first(where: Set(found).contains), !found.prefix(most).contains(first) else {
            return Array(found.prefix(most))
        }
        return found.prefix(most - 1) + [first]
    }

    private func tells(_ index: Int) -> Bool {
        Self.texts(of: nodes[index].content).contains { $0.kind != .control && !$0.text.allSatisfy(\.isWhitespace) }
    }

    // MARK: - Effects

    /// Nil when not all of it was read.
    func vicinity(of target: Int) -> Vicinity? {
        let scope = scope(of: target)
        let candidates = [scope.whole.map { scope.path[$0] }, nodes[target].parent].compactMap { $0 }
        let member = candidates.first { $0 != 0 && !Self.containerRoles.contains(nodes[$0].content.role) } ?? target
        guard let parent = nodes[member].parent else { return nil }
        return contents(of: nodes[member].element, in: nodes[parent].element).map {
            Vicinity(parent: nodes[parent].element, member: nodes[member].element, contents: $0)
        }
    }

    /// A member that is gone has no content. Nil when it is not known whether it is gone.
    func contents(of member: AXElement, in parent: AXElement) -> [NodeContent]? {
        guard tree.end != .time, let parent = index(of: parent), nodes[parent].isWhole else { return nil }
        guard let member = children[parent].first(where: { nodes[$0].element == member }) else { return [] }
        return isWhole[member] ? subtree(of: member).map { nodes[$0].content.withoutPassingTexts } : nil
    }

    /// Nil when an element could not be read, because it may be one of them.
    func openings(windows: [AXElement]) -> Openings? {
        guard tree.end == .complete || tree.end == .size && nodes[0].isWhole else { return nil }
        let isComplete = tree.end == .complete
        let inside = nodes.filter { Self.openingRoles.contains($0.content.role) && (isComplete || $0.depth == 1) }
        return Openings(elements: Set(windows + inside.map(\.element)), isComplete: isComplete)
    }

    // MARK: - What counts

    private func scope(of target: Int) -> Scope {
        let path = Array(sequence(first: target) { [nodes] in nodes[$0].parent }).reversed() as [Int]
        let last = path.count - 1
        // Buttons with their texts beside them: which text belongs to which button is not said.
        let beside = last > 0 ? children[path[last - 1]].compactMap(repeatable) : []
        let isBesideAlike = Set(beside).count < beside.count
        var start = isBesideAlike ? last - 1 : nil
        var whole = start
        for level in path.indices.dropFirst() where !(level == last && isControl(target)) {
            let index = path[level]
            let isListed = isRow(index) || isBesideLike(target, path[level...])
            guard isItem(index) || Self.listRoles.contains(nodes[index].content.role) && isListed else { continue }
            start = min(start ?? level, level)
            guard isListed || alike(index).contains(where: { !isWhole[$0] || !fields(in: $0).isDisjoint(with: fields(in: index)) }) else { continue }
            whole = min(whole ?? level, level)
            break
        }
        return Scope(path: path, start: start, whole: whole)
    }

    /// Whether the target is, or belongs to, an item of a list. Nil when that cannot be told: not all around
    /// it was read, or something around it has a sibling of its role. Only the parts of a split view are known to be panes.
    func isInItem(_ target: Int) -> Bool? {
        let scope = scope(of: target), path = scope.path
        if scope.whole != nil { return true }
        let isKnown = path.dropLast().allSatisfy { nodes[$0].isWhole } && path.indices.dropFirst().allSatisfy { level in
            let index = path[level]
            if level == path.count - 1, isControl(target) { return true }
            let isPart = nodes[path[level - 1]].content.role == "AXSplitGroup" && !isBesideLike(target, path[level...])
            return isPart || !isRow(index) && alike(index).isEmpty
        }
        return isKnown ? false : nil
    }

    private func alike(_ index: Int) -> [Int] { siblings(of: index).filter { nodes[$0].content.role == nodes[index].content.role } }

    /// `path` leads to the target from an element. A sibling of that element holds something like the target.
    private func isBesideLike(_ target: Int, _ path: ArraySlice<Int>) -> Bool {
        alike(path.first!).contains { holdsLike(target, $0, path) }
    }

    /// Two of these side by side show a list: the same control again, or links.
    private func repeatable(_ index: Int) -> Look? {
        isControl(index) ? look(index) : nodes[index].content.role == "AXLink" ? Look(role: "AXLink", texts: []) : nil
    }

    private func isRow(_ index: Int) -> Bool {
        ["AXRow", "AXCell"].contains(nodes[index].content.role)
            || nodes[index].parent.map { Self.listRoles.contains(nodes[$0].content.role) } ?? false
    }

    private func isItem(_ index: Int) -> Bool {
        let role = nodes[index].content.role
        guard !Self.containerRoles.contains(role) else { return false }
        return isRow(index) || !alike(index).isEmpty
    }

    /// `path` leads to the target from the level of `index`. A control is known by its name wherever it
    /// is, anything else by the same place in the same kind of element.
    private func holdsLike(_ target: Int, _ index: Int, _ path: ArraySlice<Int>) -> Bool {
        if isControl(target) { return controls[index].contains(look(target)) }
        guard let first = path.first, nodes[index].content.role == nodes[first].content.role else { return false }
        return path.count == 1 || children[index].contains { holdsLike(target, $0, path.dropFirst()) }
    }

    private func parts(of scope: Scope) -> [Part] {
        let target = scope.path.last!
        guard let start = scope.start else {
            return (isControl(target) && !isField(target) ? subtree(of: target) : [target]).map { Part(index: $0, isInPane: false) }
        }
        var found: [Part] = []
        for level in start..<scope.path.count {
            let index = scope.path[level]
            if level == scope.whole {
                let known = parts[index] ?? subtree(of: index).map { Part(index: $0, isInPane: false) }
                parts[index] = known
                return found + known
            }
            found.append(Part(index: index, isInPane: true, isOnPath: true))
            let next = level + 1 < scope.path.count ? scope.path[level + 1] : nil
            for child in children[index] where child != next {
                // Lists and other items beside the way to the target.
                if let next, Self.listRoles.contains(nodes[child].content.role) || isRow(child) && isRow(next)
                    || holdsLike(target, child, scope.path[(level + 1)...]) { continue }
                found += subtree(of: child).map { Part(index: $0, isInPane: true) }
            }
        }
        return found
    }

    /// The value of a field that is the target does not count, because typing changes it.
    private func texts(of part: Part, target: Int) -> [Fingerprint.Text] {
        Self.texts(of: nodes[part.index].content, isInPane: part.isInPane || part.index == target)
    }

    private func twins(of scope: Scope) -> [Fingerprint.Twins] {
        guard let start = scope.start else { return [] }
        return (max(start, 1)..<scope.path.count).compactMap { level in
            let index = scope.path[level], parent = scope.path[level - 1]
            let looks = looks[parent] ?? Dictionary(grouping: children[parent].indices) { look(children[parent][$0]) }
            self.looks[parent] = looks
            let places = looks[look(index)]!
            return places.count < 2 ? nil : Fingerprint.Twins(level: level, place: children[parent].firstIndex(of: index)!, places: places)
        }
    }

    private func look(_ index: Int) -> Look {
        Look(role: nodes[index].content.role, texts: isControl(index)
            ? [Fingerprint.Text(kind: .control, text: name(index))] : texts[index].filter { $0.kind != .control })
    }

    private func certainty(of scope: Scope, _ parts: [Part], _ found: [Fingerprint.Text]) -> Fingerprint.Certainty {
        let target = scope.path.last!
        let isUnread = parts.contains { part in
            let node = nodes[part.index]
            let isValueLeftOut = isField(part.index) && (part.isInPane || part.index == target)
            return node.content.unread.contains(.label) || node.content.unread.contains(.value) && !isValueLeftOut
                || !node.isWhole && !(part.isInPane && part.isOnPath)
        }
        guard tree.end != .time, !isUnread else { return .unread }
        // Observing again would not read a secure field either.
        if parts.contains(where: { !$0.isInPane && $0.index != target && nodes[$0.index].content.isSecure }) { return .indistinct }
        if isToldOnlyByPassingTexts(scope) { return .indistinct }
        func hasNamesake(in places: some Sequence<Int>) -> Bool { places.contains { $0 != target && isAlike($0, target) } }
        if isControl(target), name(target).isEmpty,
           scope.whole == nil ? hasNamesake(in: nodes.indices) : hasNamesake(in: parts.lazy.map(\.index)) { return .indistinct }
        if scope.whole == nil || found.contains(where: { $0.kind != .control }) { return .known }
        // Rarely gets here, which matters because this looks at the whole window.
        let own = isControl(target) ? texts[target].filter { $0.kind == .control }.count : 0
        return found.count <= own && !hasNamesake(in: nodes.indices) ? .known : .indistinct
    }

    /// An item that shows nothing else that could name it, or that differs from its twins in nothing else.
    private func isToldOnlyByPassingTexts(_ scope: Scope) -> Bool {
        guard let whole = scope.whole else { return false }
        let isUnnamed = (whole..<scope.path.count).contains { level in
            let index = scope.path[level]
            guard !passing[index].isEmpty, texts[index].allSatisfy({ $0.kind == .control || PassingText.isDateOrNumber($0.text) }) else { return false }
            return level == whole || isEntry(scope.path[level...])
        }
        return isUnnamed || twins(of: scope).contains { twins in
            let siblings = children[scope.path[twins.level - 1]]
            return twins.places.contains { passing[siblings[$0]] != passing[siblings[twins.place]] }
        }
    }

    /// Whether what `path` starts with, on the way to the target at its end, is an item of its own and not
    /// a part of one, such as a cell, which the other parts may name.
    private func isEntry(_ path: ArraySlice<Int>) -> Bool {
        let index = path.first!, role = nodes[index].content.role
        return role == "AXRow" || nodes[index].parent.map { Self.listRoles.contains(nodes[$0].content.role) } ?? false
            || role != "AXCell" && isItem(index) && isBesideLike(path.last!, path)
    }

    // MARK: - The tree

    func index(of element: AXElement) -> Int? { nodes.firstIndex { $0.element == element } }

    private func isControl(_ index: Int) -> Bool { Self.controlRoles.contains(nodes[index].content.role) }

    private func isField(_ index: Int) -> Bool { AccessibilityDriver.textRoles.contains(nodes[index].content.role) }

    private func name(_ index: Int) -> String {
        nodes[index].content.label ?? (isField(index) ? "" : texts[index].map(\.text).joined(separator: " "))
    }

    private func isAlike(_ index: Int, _ other: Int) -> Bool {
        isControl(index) && look(index) == look(other)
    }

    private func fields(in index: Int) -> Set<Look> { controls[index].filter { AccessibilityDriver.textRoles.contains($0.role) } }

    private func siblings(of index: Int) -> [Int] { nodes[index].parent.map { children[$0].filter { $0 != index } } ?? [] }

    /// In reading order.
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
