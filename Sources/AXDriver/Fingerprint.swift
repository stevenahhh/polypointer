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
    /// The elements of the item whose name the app answers with kAXErrorFailure, as it does every time. They add no text, and an
    /// element whose name is unanswered is not the same as one that has none. They are the elements and not their places in the tree, which
    /// move when anything comes into the window.
    var unanswered: [AXElement] = []
}

/// An element to read again right before an action, with what it showed.
struct Reading: Sendable {
    let element: AXElement
    let texts: [Fingerprint.Text]
    let isInPane: Bool
    /// Nil for a field.
    let children: [AXElement]?
    /// What a control is set to, which is not among the texts.
    var setting: AXContent?
    /// Its name was answered with kAXErrorFailure.
    var isNameUnanswered = false
    /// Another title bar button than the target, or below one. Parts that say nothing come and go there, so its children are not
    /// compared; a new one that says something is a change.
    var isOfWindowButton = false
    /// Below such a button and says nothing, so it may be gone.
    var maybeGone = false
}

/// The item around an element, or else what directly contains it, as far as it is not a whole window,
/// page or list. A change in it can be the effect of an action on the element.
struct Vicinity: Hashable, Sendable {
    let parent: AXElement
    let member: AXElement
}

/// A tree with its elements by parent.
final class TreeOutline {
    static let controlRoles = AccessibilityDriver.textRoles.union([
        "AXSecureTextField", "AXButton", "AXCheckBox", "AXRadioButton", "AXSwitch", "AXPopUpButton", "AXMenuButton",
        "AXSlider", "AXIncrementor", "AXDisclosureTriangle", "AXColorWell", "AXScrollBar", "AXMenu", "AXMenuItem",
    ])
    static let listRoles: Set<String> = ["AXList", "AXTable", "AXOutline", "AXGrid", "AXBrowser"]
    private static let containerRoles = listRoles.union(["AXWindow", "AXSheet", "AXWebArea", "AXScrollArea", "AXSplitGroup", "AXTabGroup"])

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
        /// False when `whole` is only a row of buttons or links with the target in it.
        let isInItem: Bool
    }

    private struct Part {
        let index: Int
        let isInPane: Bool
        var isOnPath = false
    }

    let tree: WindowTree
    let nodes: [Node]
    let children: [[Int]]
    private let isControl: [Bool]
    let isField: [Bool]
    /// Rows, cells and what is directly in a list.
    let isRow: [Bool]
    /// Of each element alone, without what changes by itself.
    private let ownTexts: [[Fingerprint.Text]]
    /// Of each element with everything inside it.
    private var texts: [[Fingerprint.Text]]
    /// The texts that were left out.
    private var passing: [[Fingerprint.Text]]
    private var controls: [Set<Look>]
    private var isWhole: [Bool]
    // What was worked out for one target and serves the others too. All of it depends on the tree alone.
    private var parts: [Int: [Part]] = [:]
    private var looks: [Int: [Look: [Int]]] = [:]
    private var ownLooks: [Look?]
    private var alikes: [[Int]?]
    private var isBesideAlike: [Int: Bool] = [:]

    init(_ tree: WindowTree) {
        self.tree = tree
        nodes = tree.nodes
        children = tree.childIndices
        isControl = nodes.map { Self.controlRoles.contains($0.content.role) }
        isField = nodes.map { AccessibilityDriver.textRoles.contains($0.content.role) }
        isRow = nodes.map { [nodes] node in
            ["AXRow", "AXCell"].contains(node.content.role) || node.parent.map { Self.listRoles.contains(nodes[$0].content.role) } ?? false
        }
        let all = nodes.map { Self.allTexts(of: $0.content) }
        ownTexts = all.map { $0.filter { $0.kind != .passing } }
        texts = ownTexts
        passing = all.map { $0.filter { $0.kind == .passing } }
        controls = Array(repeating: [], count: nodes.count)
        ownLooks = Array(repeating: nil, count: nodes.count)
        alikes = Array(repeating: nil, count: nodes.count)
        isWhole = nodes.map(\.isWhole)
        // Children always come after their parent.
        for index in nodes.indices.reversed() {
            if !isField[index] {
                texts[index] += children[index].flatMap { texts[$0] }
                passing[index] += children[index].flatMap { passing[$0] }
            }
            controls[index] = children[index].reduce(into: []) { $0.formUnion(controls[$1]) }
            isWhole[index] = isWhole[index] && children[index].allSatisfy { isWhole[$0] }
            if isControl[index] { controls[index].insert(look(index)) }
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
        let isShared = scope.start != nil && scope.start == scope.whole && !isField[target]
        let found = isShared ? texts[scope.path[scope.whole!]] : parts.flatMap { texts(of: $0, target: target) }
        let twins = twins(of: scope)
        return Fingerprint(
            texts: found, twins: twins, certainty: certainty(of: scope, parts, found, twins),
            unanswered: parts.filter { nodes[$0.index].content.unanswered.contains(.label) }.map { nodes[$0.index].element })
    }

    /// The subroles of the buttons that the system puts in the title bar of a window.
    private static let windowButtonSubroles: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]

    /// A close, minimize, zoom or full screen button that is a direct child of the window. The system adds and removes parts of it
    /// by itself, some time after the window opens and when its state changes. A button with such a subrole anywhere else is none.
    private func isWindowButton(_ index: Int) -> Bool {
        nodes[index].parent == 0 && nodes[index].content.role == "AXButton"
            && Self.windowButtonSubroles.contains(nodes[index].content.subrole ?? "")
    }

    /// The window button that `index` is or lies below.
    private func windowButton(containing index: Int) -> Int? {
        var next: Int? = index
        while let current = next {
            if isWindowButton(current) { return current }
            next = nodes[current].parent
        }
        return nil
    }

    /// Whether `index` is a window button or lies below one, and the target is not that button and does not lie below it.
    private func isInOtherWindowButton(_ index: Int, target: Int) -> Bool {
        windowButton(containing: index).map { $0 != windowButton(containing: target) } ?? false
    }

    /// Whether `index` lies below a window button that does not hold the target, and says nothing. The system adds and removes such parts
    /// by itself, so they are no part of the item of the target. What says something is shown, counted and compared as anywhere else.
    private func isBelowOtherWindowButton(_ index: Int, target: Int) -> Bool {
        windowButton(containing: index) != index && isInOtherWindowButton(index, target: target) && Self.saysNothing(nodes[index].content)
    }

    /// No name, no value, no control and no identifier, and nothing that was not read or not answered.
    static func saysNothing(_ content: NodeContent) -> Bool {
        allTexts(of: content).isEmpty && !controlRoles.contains(content.role) && !content.isSecure && content.unread.isEmpty
            && content.unanswered.isEmpty && (content.identifier ?? "").isEmpty
    }

    /// All that the fingerprint of the target comes from, except the target itself, and the elements of `shown`. A window button and
    /// what lies below it is read again by its own content and not by its children, unless the target is that button or lies below it.
    /// What says nothing there is read again too, so that it is a change when it begins to say something.
    func evidence(of target: Int, withTold: Bool, shown: [Shown] = []) -> [Reading] {
        let scope = scope(of: target)
        func reading(_ part: Part) -> Reading {
            Reading(
                element: nodes[part.index].element, texts: texts(of: part, target: target), isInPane: part.isInPane,
                children: isField[part.index] || isInOtherWindowButton(part.index, target: target)
                    ? nil : children[part.index].map { nodes[$0].element },
                isNameUnanswered: nodes[part.index].content.unanswered.contains(.label),
                isOfWindowButton: !isField[part.index] && isInOtherWindowButton(part.index, target: target),
                maybeGone: isBelowOtherWindowButton(part.index, target: target))
        }
        let twins = twins(of: scope).flatMap { twins in
            let parent = scope.path[twins.level - 1]
            let others = twins.places.filter { $0 != twins.place }.flatMap { subtree(of: children[parent][$0]) }
            return [reading(Part(index: parent, isInPane: true))] + others.map { reading(Part(index: $0, isInPane: false)) }
        }
        let silent = itemParts(of: scope).filter { $0.index != target && isBelowOtherWindowButton($0.index, target: target) }
        let parts = parts(of: scope).filter { $0.index != target }
        let counted = Set(parts.filter { !$0.isInPane }.map(\.index) + [target])
        let told = (withTold ? telling(target) ?? [] : []) + shown.flatMap(\.elements)
        let toldElsewhere = Set(told).subtracting([target]).filter { !counted.contains($0) || isPopUp($0) }.sorted().map { index in
            Reading(
                element: nodes[index].element, texts: ownTexts[index], isInPane: false, children: nil,
                setting: isPopUp(index) ? nodes[index].content.value : nil,
                isNameUnanswered: nodes[index].content.unanswered.contains(.label))
        }
        return twins + toldElsewhere + parts.map(reading) + silent.map(reading)
    }

    // MARK: - What must stay the same after an approval

    /// See `Section`. A row of buttons or links beside the target is no item here, or it would hide the rest of a dialog.
    func section(of target: Int, isInWebContent: Bool?, isInDialogWindow: Bool) -> Section {
        let scope = scope(of: target)
        let names = [nodes[target].content.label ?? ""] + subtree(of: target).dropFirst().flatMap { ownTexts[$0].map(\.text) }
        let given = names.filter { !$0.allSatisfy(\.isWhitespace) }
        let isSending = !isField[target] && !given.isEmpty && given.allSatisfy(Section.onlySends)
        let place = place(of: target, scope, isInWebContent: isInWebContent, isInDialogWindow: isInDialogWindow)
        // A button in an item is about that item, and not about all that is ticked.
        var boxed: [AXElement] = []
        if case .parts(_, _, let lists, _) = place, !scope.isInItem { boxed = lists }
        return Section(place: place, isSending: isSending, boxed: boxed)
    }

    private func place(of target: Int, _ scope: Scope, isInWebContent: Bool?, isInDialogWindow: Bool) -> Section.Place {
        let around = scope.path.dropLast()
        func role(_ index: Int) -> String { nodes[index].content.role }
        func elements(_ indices: [Int]) -> [AXElement] { indices.map { nodes[$0].element } }

        if isInWebContent == false {
            if let dialog = around.last(where: { ["AXSheet", "AXPopover", "AXDrawer"].contains(role($0)) }) { return .whole(nodes[dialog].element) }
            if isInDialogWindow { return .whole(nodes[0].element) }
        }
        let isRead = nodes.allSatisfy(\.isWhole)
        let lists = nodes.indices.filter { Self.listRoles.contains(role($0)) }
        var item: [String] = [], settings: [Int] = []
        if scope.isInItem, let whole = scope.whole {
            // A group beside one that was not read whole only seems to be an item.
            guard isInWebContent == false || isRead || isRow[scope.path[whole]] else { return .unknown }
            let parts = parts(of: scope)
            guard !parts.contains(where: { isUnread($0, target: target) }) else { return .unknown }
            item = parts.flatMap { part in
                texts(of: part, target: target).filter { $0.kind != .control }.map(\.text)
                    + (nodes[part.index].content.unanswered.contains(.label) ? [Section.unansweredName] : [])
            }
            settings = parts.map(\.index).filter { Section.settingRoles.contains(role($0)) }
            guard isInWebContent == false else { return .parts(item: item, window: nil, lists: [], settings: elements(settings)) }
        }
        guard isInWebContent == false else {
            let page = around.first { role($0) == "AXWebArea" } ?? 0, inside = Set(subtree(of: page))
            return .page(nodes[page].element, lists: elements(lists.filter(inside.contains)))
        }

        let containers = Self.listRoles.union(["AXSplitGroup", "AXScrollArea", "AXWebArea"])
        guard nodes.contains(where: { containers.contains($0.content.role) }) else { return .whole(nodes[0].element) }
        // What is missing in a list are more rows. Anywhere else it can be a list that nobody knows of.
        let inLists = Set(lists.flatMap(subtree))
        guard isRead || nodes.indices.allSatisfy({ nodes[$0].isWhole || inLists.contains($0) }) else { return .unknown }
        guard !scope.isInItem else {
            return .parts(item: item, window: nodes[0].element, lists: elements(lists.filter { !around.contains($0) }), settings: elements(settings))
        }
        let roles = Section.settingRoles.union(Section.lineRoles)
        settings = nodes.indices.filter { roles.contains(role($0)) && !inLists.contains($0) && !(isField[$0] && $0 == target) }
        return .parts(item: [], window: nodes[0].element, lists: elements(lists), settings: elements(settings))
    }

    // MARK: - What the person is told

    /// The texts that tell a person which item the target belongs to. With `withTold`, `evidence` has all of them. They
    /// are compared, also the values that the person does not see.
    func surroundings(of target: Int) -> Surroundings {
        guard let found = telling(target) else { return .unknown }
        var texts = found.map(told)
        // The last element can be the first of the item, whose text must not be cut off.
        if texts.joined().count > Surroundings.maxTexts, let last = texts.popLast()?.last {
            texts = [Array(texts.joined().prefix(Surroundings.maxTexts - 1)), [last]] + texts
        }
        return Surroundings(Array(texts.joined()))
    }

    func told(_ index: Int) -> [String] {
        ownTexts[index].filter { $0.kind != .control && !$0.text.allSatisfy(\.isWhitespace) }.map(\.text)
    }

    /// The nearest elements with a text, but as the last one the first in the item, which often is its name.
    private func telling(_ target: Int) -> [Int]? {
        let most = Surroundings.maxTexts
        guard let found = near(target, where: { !told($0).isEmpty }) else { return nil }
        guard found.count > most, let first = subtree(of: 0).first(where: Set(found).contains), !found.prefix(most).contains(first) else {
            return Array(found.prefix(most))
        }
        return found.prefix(most - 1) + [first]
    }

    /// All elements that tell something, nearest first: in the items of the target, and without an item in the closest
    /// element around it that has one. Of a window or a list only what is directly beside the target counts then. The
    /// label of the target is not among them. Nil when something so near was not read.
    func near(_ target: Int, where tells: (Int) -> Bool, including isWanted: (Int) -> Bool = { _ in false }) -> [Int]? {
        let scope = scope(of: target), path = scope.path
        let counted = Set(parts(of: scope).map(\.index))
        let own = isControl[target] || nodes[target].content.label != nil ? [] : subtree(of: target).dropFirst().filter(tells)
        var around: [Int] = []
        for level in path.indices.dropLast().reversed() {
            let siblings = children[path[level]], place = siblings.firstIndex(of: path[level + 1])!
            let isCounted = scope.start.map { level >= $0 } ?? false
            let isContainer = Self.containerRoles.contains(nodes[path[level]].content.role)
            let isLast = !around.contains(where: tells) && (own.isEmpty || scope.whole == nil) && (!isContainer || level == path.count - 2)
            guard isCounted || isLast else { break }
            let near = siblings.indices.filter { $0 != place }.sorted { (abs($0 - place), $0) < (abs($1 - place), $1) }
                .flatMap { subtree(of: siblings[$0]) } + (isContainer ? [] : [path[level]])
            let candidates = near.filter { isCounted ? counted.contains($0) : !isContainer || children[$0].isEmpty }
            guard tree.end != .time, candidates.allSatisfy({ index in
                (nodes[index].isWhole || index == path[level]) && nodes[index].content.unread.isDisjoint(with: [.label, .value])
            }) else { return nil }
            around += candidates.filter { tells($0) || isWanted($0) }
        }
        return own + around
    }

    /// Also one that changes by itself.
    func hasText(_ index: Int) -> Bool {
        Self.allTexts(of: nodes[index].content).contains { $0.kind != .control && !$0.text.allSatisfy(\.isWhitespace) }
    }

    // MARK: - Effects

    func vicinity(of target: Int) -> Vicinity? {
        let scope = scope(of: target)
        let candidates = [scope.whole.map { scope.path[$0] }, nodes[target].parent].compactMap { $0 }
        let member = candidates.first { $0 != 0 && !Self.containerRoles.contains(nodes[$0].content.role) } ?? target
        return nodes[member].parent.map { Vicinity(parent: nodes[$0].element, member: nodes[member].element) }
    }

    /// Whether there is a secure text field in an element. Nil when not everything in it could be read.
    func asksPassword(_ index: Int) -> Bool? {
        subtree(of: index).contains { nodes[$0].content.isSecure } ? true : isWhole[index] ? false : nil
    }

    // MARK: - What counts

    private func scope(of target: Int) -> Scope {
        var path = [target]
        while let parent = nodes[path[path.count - 1]].parent { path.append(parent) }
        path.reverse()
        let last = path.count - 1
        // Buttons with their texts beside them: which text belongs to which button is not said.
        var start = last > 0 && hasAlike(path[last - 1]) ? last - 1 : nil
        var whole = start
        var isInItem = false
        for level in path.indices.dropFirst() where !(level == last && isControl[target]) {
            let index = path[level]
            let isListed = isRow[index] || isBesideLike(target, path[level...])
            guard isItem(index) || Self.listRoles.contains(nodes[index].content.role) && isListed else { continue }
            start = min(start ?? level, level)
            guard isListed || alike(index).contains(where: { !isWhole[$0] || !fields(in: $0).isDisjoint(with: fields(in: index)) }) else { continue }
            whole = min(whole ?? level, level)
            isInItem = true
            break
        }
        return Scope(path: path, start: start, whole: whole, isInItem: isInItem)
    }

    /// Whether the target is, or belongs to, an item of a list. Nil when that cannot be told: not all around
    /// it was read, or something around it has a sibling of its role and is not known to be a pane. Known are
    /// the parts of a split view and, outside of web content, where no page can claim a role, what is beside
    /// a splitter or in a toolbar.
    func isInItem(_ target: Int, isOutsideOfWeb: Bool) -> Bool? {
        let scope = scope(of: target), path = scope.path
        if scope.whole != nil { return true }
        let toolbar = isOutsideOfWeb ? path.firstIndex { nodes[$0].content.role == "AXToolbar" } : nil
        let isKnown = path.dropLast().allSatisfy { nodes[$0].isWhole } && path.indices.dropFirst().allSatisfy { level in
            let index = path[level]
            if level == path.count - 1, isControl[target] { return true }
            guard !isRow[index], !isBesideLike(target, path[level...]) else { return false }
            let parent = path[level - 1]
            // Among all that is in the parent, not only what has the same role.
            let isBesideSplitter = isOutsideOfWeb && children[parent].contains { nodes[$0].content.role == "AXSplitter" }
            return alike(index).isEmpty || nodes[parent].content.role == "AXSplitGroup" || isBesideSplitter
                || toolbar.map { $0 < level } ?? false
        }
        return isKnown ? false : nil
    }

    /// The siblings of the same role.
    private func alike(_ index: Int) -> [Int] {
        if let known = alikes[index] { return known }
        let role = nodes[index].content.role
        let found = nodes[index].parent.map { children[$0].filter { $0 != index && nodes[$0].content.role == role } } ?? []
        alikes[index] = found
        return found
    }

    /// Whether two of the elements directly in this one show a list by themselves.
    private func hasAlike(_ parent: Int) -> Bool {
        if let known = isBesideAlike[parent] { return known }
        let beside = children[parent].compactMap(repeatable)
        let found = Set(beside).count < beside.count
        isBesideAlike[parent] = found
        return found
    }

    /// `path` leads to the target from an element. A sibling of that element holds something like the target.
    private func isBesideLike(_ target: Int, _ path: ArraySlice<Int>) -> Bool {
        alike(path.first!).contains { holdsLike(target, $0, path) }
    }

    /// Two of these side by side show a list: the same control again, or links.
    private func repeatable(_ index: Int) -> Look? {
        isControl[index] ? look(index) : nodes[index].content.role == "AXLink" ? Look(role: "AXLink", texts: []) : nil
    }

    private func isItem(_ index: Int) -> Bool {
        let role = nodes[index].content.role
        guard !Self.containerRoles.contains(role) else { return false }
        return isRow[index] || !alike(index).isEmpty
    }

    /// `path` leads to the target from the level of `index`. A control is known by its name wherever it
    /// is, anything else by the same place in the same kind of element.
    private func holdsLike(_ target: Int, _ index: Int, _ path: ArraySlice<Int>) -> Bool {
        if isControl[target] { return controls[index].contains(look(target)) }
        guard let first = path.first, nodes[index].content.role == nodes[first].content.role else { return false }
        return path.count == 1 || children[index].contains { holdsLike(target, $0, path.dropFirst()) }
    }

    private func parts(of scope: Scope) -> [Part] {
        let target = scope.path.last!
        return itemParts(of: scope).filter { !isBelowOtherWindowButton($0.index, target: target) }
    }

    private func itemParts(of scope: Scope) -> [Part] {
        let target = scope.path.last!
        guard let start = scope.start else {
            return (isControl[target] && !isField[target] ? subtree(of: target) : [target]).map { Part(index: $0, isInPane: false) }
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
                if let next, Self.listRoles.contains(nodes[child].content.role) || isRow[child] && isRow[next]
                    || holdsLike(target, child, scope.path[(level + 1)...]) { continue }
                found += subtree(of: child).map { Part(index: $0, isInPane: true) }
            }
        }
        return found
    }

    private func isUnread(_ part: Part, target: Int) -> Bool { unreadPart(part, target: target) != nil }

    private func unreadPart(_ part: Part, target: Int) -> EventTrail.Part? {
        let node = nodes[part.index]
        let isValueLeftOut = isField[part.index] && (part.isInPane || part.index == target)
        if node.content.unread.contains(.label) { return .unreadLabel }
        if node.content.unread.contains(.value) && !isValueLeftOut { return .unreadValue }
        return !node.isWhole && !(part.isInPane && part.isOnPath) ? .itemNotWhole : nil
    }

    /// Which part of the item of `target` made its fingerprint unread, by name.
    func unreadPart(of target: Int) -> EventTrail.Part? { unreadParts(of: target).first?.part }

    /// Every part of the item of `target` that makes its fingerprint unread, and where it is.
    func unreadParts(of target: Int) -> [(part: EventTrail.Part, index: Int)] {
        parts(of: scope(of: target)).compactMap { part in unreadPart(part, target: target).map { ($0, part.index) } }
    }

    /// The roles from the window down to an element, never a text.
    func rolePath(to index: Int) -> String { tree.path(to: index).compactMap { element in nodes.first { $0.element == element }?.content.role }.joined(separator: "/") }

    /// The value of a field that is the target does not count, because typing changes it.
    private func texts(of part: Part, target: Int) -> [Fingerprint.Text] {
        part.isInPane || part.index == target ? ownTexts[part.index].filter { $0.kind != .field } : ownTexts[part.index]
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
        if let known = ownLooks[index] { return known }
        let look = Look(role: nodes[index].content.role, texts: isControl[index]
            ? [Fingerprint.Text(kind: .control, text: name(index))] : texts[index].filter { $0.kind != .control })
        ownLooks[index] = look
        return look
    }

    private func certainty(
        of scope: Scope, _ parts: [Part], _ found: [Fingerprint.Text], _ twins: [Fingerprint.Twins]
    ) -> Fingerprint.Certainty {
        let target = scope.path.last!
        guard tree.end != .time, !parts.contains(where: { isUnread($0, target: target) }) else { return .unread }
        // Observing again would not read a secure field either.
        if parts.contains(where: { !$0.isInPane && $0.index != target && nodes[$0.index].content.isSecure }) { return .indistinct }
        if isToldOnlyByPassingTexts(scope, twins) { return .indistinct }
        func hasNamesake(in places: some Sequence<Int>) -> Bool { places.contains { $0 != target && isAlike($0, target) } }
        if isControl[target], name(target).isEmpty,
           scope.whole == nil ? hasNamesake(in: nodes.indices) : hasNamesake(in: parts.lazy.map(\.index)) { return .indistinct }
        if scope.whole == nil || found.contains(where: { $0.kind != .control }) { return .known }
        // Rarely gets here, which matters because this looks at the whole window.
        let own = isControl[target] ? texts[target].filter { $0.kind == .control }.count : 0
        return found.count <= own && !hasNamesake(in: nodes.indices) ? .known : .indistinct
    }

    /// An item that shows nothing else that could name it, or that differs from its twins in nothing else.
    private func isToldOnlyByPassingTexts(_ scope: Scope, _ twins: [Fingerprint.Twins]) -> Bool {
        guard let whole = scope.whole else { return false }
        let isUnnamed = (whole..<scope.path.count).contains { level in
            let index = scope.path[level]
            guard !passing[index].isEmpty, texts[index].allSatisfy({ $0.kind == .control || PassingText.isDateOrNumber($0.text) }) else { return false }
            return level == whole || isEntry(scope.path[level...])
        }
        return isUnnamed || twins.contains { twins in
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

    private func name(_ index: Int) -> String {
        nodes[index].content.label ?? (isField[index] ? "" : texts[index].map(\.text).joined(separator: " "))
    }

    private func isAlike(_ index: Int, _ other: Int) -> Bool {
        isControl[index] && look(index) == look(other)
    }

    private func fields(in index: Int) -> Set<Look> { controls[index].filter { AccessibilityDriver.textRoles.contains($0.role) } }

    /// In reading order.
    func subtree(of index: Int) -> [Int] {
        var order: [Int] = []
        var stack = [index]
        while let next = stack.popLast() {
            order.append(next)
            stack.append(contentsOf: children[next].reversed())
        }
        return order
    }
}
