import Foundation
import SeatCore
import Synchronization
import Testing
@testable import AXDriver
@testable import SystemKit

/// SplitMix64, so that every run makes the same lists.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A window with a list whose elements can show other items later, as lists that reuse their rows do.
struct RandomList: Sendable {
    enum Name: String, CaseIterable { case text, link, field, button }
    enum Shape: String, CaseIterable { case row, cell, group, beside }
    enum Aim: String, CaseIterable { case delete, name, item, type }

    /// What the person sees of one item. Items that look the same are the same to everybody.
    struct Item: Hashable, Sendable {
        var section: String
        var name: String
        var extras: [String]
        /// Beside the elements of the item. The driver does not take it for a part of the item.
        var heading: String?

        var withoutHeading: Item { Item(section: section, name: name, extras: extras) }
    }

    struct Slot: Sendable {
        var parent: Int32 = 0
        var item: Int32?
        var heading: Int32?
        var name: Int32 = 0
        var extras: [Int32] = []
        var delete: Int32?
        var ticking: Int32?
        /// Everything the slot consists of, and the elements of it that are directly in the parent.
        var all: [Int32] = []
        var top: [Int32] = []
    }

    /// A text in every item that changes by itself. Nobody can tell an unread counter from a name.
    enum Ticking: String, CaseIterable { case clock, relative, percentage, progress, counter }

    enum Twin: String { case none, plain, withButtons }

    struct Write: Sendable { let id: Int32, isLabel: Bool, text: String }

    let name: Name
    let shape: Shape
    /// The list is inside an item with a title.
    let isNested: Bool
    let isTitleField: Bool
    /// Each item has a list inside it, with its parts as the entries.
    let inner: String
    /// The items are not built alike.
    let isUnlike: Bool
    /// The role of the items themselves: a row, a cell or a group, or a list, a table or another container.
    let itemRole: String
    let hasHeading: Bool
    let twin: Twin
    let isDeleteOnOne: Bool
    let ticking: Ticking?
    /// Nothing but a time names the items.
    let isNamedByTime: Bool
    let summary: String
    private(set) var slots: [Slot] = []
    private(set) var titles: [Int32?] = []
    private(set) var sectionOf: [Int] = []
    var shown: [Item] = []
    var form: Int32?

    static let names = ["Alice", "Bob", "Carol", "Dave", "Erin", "Frank", "Grace"]
    private static let times = ["1 min ago", "2 min ago", "3 min ago", "4 min ago", "5 min ago", "6 min ago", "7 min ago"]
    private static let dates = ["today", "yesterday", "Monday"]
    static let lists = ["AXList", "AXTable"]
    static let boxes = ["AXScrollArea", "AXSplitGroup", "AXTabGroup", "AXWebArea"]

    init(in app: FakeApp, using random: inout SeededGenerator) {
        name = Name.allCases.randomElement(using: &random)!
        shape = Shape.allCases.randomElement(using: &random)!
        let container = ["", "AXList", "AXTable", "AXGroup"].randomElement(using: &random)!
        isNested = shape == .group && Int.random(in: 0..<4, using: &random) == 0
        let depth = shape == .beside ? 0 : Int.random(in: 0...2, using: &random)
        let extraCount = Int.random(in: 0...2, using: &random)
        let hasEdit = Bool.random(using: &random)
        let isOnOne = shape != .beside && Int.random(in: 0..<5, using: &random) == 0
        let hasSidebar = Bool.random(using: &random)
        // One group alone says nowhere that it is an item of a list.
        let mayBeSingle = container == "AXList" || container == "AXTable" || shape == .row || shape == .cell
        let count = shape == .beside || !mayBeSingle ? Int.random(in: 2...6, using: &random) : Int.random(in: 1...6, using: &random)
        inner = shape == .beside ? "" : ["", "", "", "AXList", "AXTable"].randomElement(using: &random)!
        let isNameOutside = Bool.random(using: &random)
        isTitleField = isNested && Bool.random(using: &random)
        let outer = Bool.random(using: &random) ? "AXGroup" : "AXRow"
        let isMixed = shape != .beside && Int.random(in: 0..<5, using: &random) == 0
        let isFieldPressable = Bool.random(using: &random)
        // Of its own, so that the rest of the lists stays as it was.
        var side = SeededGenerator(state: random.state ^ 0x5EED)
        ticking = Bool.random(using: &side) ? Ticking.allCases.randomElement(using: &side)! : nil
        isNamedByTime = name == .text && Int.random(in: 0..<6, using: &side) == 0
        let own = shape == .row ? "AXRow" : shape == .cell ? "AXCell" : "AXGroup"
        let isContainer = shape == .group && Int.random(in: 0..<3, using: &side) == 0
        itemRole = isContainer ? (Self.lists + Self.lists + Self.lists + Self.boxes).randomElement(using: &side)! : own
        // A list or another container is only an item beside one with the same parts.
        isDeleteOnOne = isOnOne && !isContainer
        isUnlike = isMixed && !isContainer
        // The list scrolls beside another one with rows of its own, which can have the same button.
        twin = !hasSidebar && Int.random(in: 0..<4, using: &side) == 0 ? (Bool.random(using: &side) ? .withButtons : .plain) : .none
        hasHeading = shape != .beside && Int.random(in: 0..<6, using: &side) == 0
        let section = isNested && Int.random(in: 0..<4, using: &side) == 0 ? Self.lists.randomElement(using: &side)! : outer
        let (itemRole, hasHeading, isDeleteOnOne, isUnlike) = (itemRole, hasHeading, isDeleteOnOne, isUnlike)
        summary = "\(shape) \(itemRole) in '\(container)', heading beside it \(hasHeading), other list \(twin), name in \(name), depth \(depth), extras \(extraCount), edit \(hasEdit), "
            + "one delete \(isDeleteOnOne), sidebar \(hasSidebar), items \(count), nested \(isNested) in \(section), title in field \(isTitleField), "
            + "inside '\(inner)', name outside of it \(isNameOutside), unlike \(isUnlike), "
            + "ticking \(ticking.map(\.rawValue) ?? "nothing"), named by a time \(isNamedByTime)"

        var next: Int32 = 100
        func add(_ role: String, _ label: String? = nil, to parent: Int32, _ configure: (inout FakeElement) -> Void = { _ in }) -> Int32 {
            next += 1
            app.add(next, role, label: label, to: parent, configure)
            return next
        }
        if hasSidebar {
            let sidebar = add("AXGroup", to: FakeApp.root)
            _ = add("AXStaticText", "Folders", to: sidebar)
            if Bool.random(using: &side) { _ = add("AXScrollArea", to: sidebar) }
            let pane = add("AXGroup", to: FakeApp.root)
            form = add("AXTextField", "Search", to: pane) { $0.settable = [.value] }
        }
        var pane = hasSidebar ? next - 1 : FakeApp.root
        if twin != .none {
            let table = add("AXTable", to: add("AXScrollArea", to: pane))
            for _ in 0..<2 {
                let row = add("AXRow", to: table)
                _ = add("AXStaticText", "Inbox", to: row)
                if twin == .withButtons { _ = add("AXButton", "Delete", to: row) { $0.canPress = true } }
            }
            pane = add("AXScrollArea", to: pane)
        }
        for number in 0..<(isNested ? 2 : 1) {
            var parent = pane
            if isNested {
                parent = add(section, to: pane)
                titles.append(add(isTitleField ? "AXTextField" : "AXStaticText", to: parent))
            } else {
                titles.append(nil)
            }
            if !container.isEmpty { parent = add(container, to: parent) }
            let lucky = Int.random(in: 0..<count, using: &random)
            for index in 0..<count {
                var slot = Slot(parent: parent)
                let first = next + 1
                var base = parent
                if shape != .beside {
                    if hasHeading { slot.heading = add("AXHeading", to: parent) }
                    base = add(itemRole, to: parent) { $0.settable = [.selected] }
                    slot.item = base
                }
                let depth = isUnlike ? Int.random(in: 0...2, using: &random) : depth
                let hasEdit = isUnlike ? Bool.random(using: &random) : hasEdit
                var entries = inner.isEmpty || isNameOutside ? base : add(inner, to: base)
                /// A part of its own for each text, or everything side by side.
                func place() -> Int32 {
                    var place = entries
                    let list = entries != base ? inner : itemRole
                    if Self.lists.contains(list) { place = add(list == "AXTable" ? "AXRow" : "AXGroup", to: place) }
                    for _ in 0..<depth { place = add(shape == .row ? "AXCell" : "AXGroup", to: place) }
                    return place
                }
                switch name {
                case .text: slot.name = add("AXStaticText", to: place()) { $0.canPress = true }
                case .link: slot.name = add("AXLink", to: place()) { $0.canPress = true }
                case .field:
                    slot.name = add("AXTextField", to: place()) { field in
                        field.settable = [.value]
                        field.canPress = isFieldPressable
                    }
                case .button: slot.name = add("AXButton", to: place()) { $0.canPress = true }
                }
                if !inner.isEmpty, isNameOutside { entries = add(inner, to: base) }
                let last = place()
                for _ in 0..<extraCount { slot.extras.append(add("AXStaticText", to: Bool.random(using: &random) ? last : base)) }
                if hasEdit { _ = add("AXButton", "Edit", to: last) { $0.canPress = true } }
                if !isDeleteOnOne || index == lucky { slot.delete = add("AXButton", "Delete", to: last) { $0.canPress = true } }
                if let ticking { slot.ticking = add(ticking == .progress ? "AXProgressIndicator" : "AXStaticText", to: Bool.random(using: &side) ? last : base) }
                slot.all = Array(first...next)
                slot.top = app.change { state in slot.all.filter { state.elements[parent]!.children.contains($0) } }
                slots.append(slot)
                sectionOf.append(number)
            }
        }
        let sections = titles.indices.map { titles[$0] == nil ? "" : "Order \($0)" }
        shown = sectionOf.map { Self.item(section: sections[$0], names: isNamedByTime ? Self.times : Self.names, extras: extraCount, hasHeading: hasHeading, using: &random) }
        let writes = writes(from: nil, to: shown) + ticks(using: &side)
        app.change { Self.apply(writes, to: &$0) }
    }

    private static func item(
        section: String, names: [String], extras: Int, hasHeading: Bool, using random: inout SeededGenerator
    ) -> Item {
        var item = Item(section: section, name: names.randomElement(using: &random)!, extras: (0..<extras).map { index in
            index == 0 ? dates.randomElement(using: &random)! : String(Int.random(in: 1...3, using: &random))
        })
        if hasHeading { item.heading = Self.names.randomElement(using: &random)! }
        return item
    }

    /// The same elements show other items: one is replaced, inserted or removed, or all are sorted,
    /// two are swapped, or a section shows another order.
    func reused(using random: inout SeededGenerator) -> [Item] {
        var items = shown
        let section = Int.random(in: 0..<titles.count, using: &random)
        let range = sectionOf.firstIndex(of: section)!...sectionOf.lastIndex(of: section)!
        var part = Array(items[range])
        let new = Self.item(section: part[0].section, names: isNamedByTime ? Self.times : Self.names, extras: part[0].extras.count, hasHeading: hasHeading, using: &random)
        let place = part.indices.randomElement(using: &random)!
        switch Int.random(in: 0..<(titles[section] == nil ? 5 : 6), using: &random) {
        case 0: part[place] = new
        case 1: part.insert(new, at: place); part.removeLast()
        case 2: part.remove(at: place); part.append(new)
        case 3: part.sort { ($0.name, $0.extras.joined()) < ($1.name, $1.extras.joined()) }
        case 4: part.swapAt(place, part.indices.randomElement(using: &random)!)
        default: for index in part.indices { part[index].section = "Order 7" }
        }
        items.replaceSubrange(range, with: part)
        return items
    }

    /// Time passes, and the items stay the same.
    func ticks(using random: inout SeededGenerator) -> [Write] {
        slots.compactMap { slot in
            guard let id = slot.ticking, let ticking else { return nil }
            let number = Int.random(in: 10...59, using: &random)
            let text = switch ticking {
            case .clock: "12:04:\(number)"
            case .relative: "\(number) min ago"
            case .percentage: "\(number) %"
            case .progress: "Step \(number) of 60"
            case .counter: "\(number) unread"
            }
            return Write(id: id, isLabel: false, text: text)
        }
    }

    func writes(from old: [Item]?, to new: [Item]) -> [Write] {
        slots.indices.flatMap { index -> [Write] in
            let slot = slots[index], item = new[index], before = old?[index]
            var writes: [Write] = []
            if before?.name != item.name { writes.append(Write(id: slot.name, isLabel: name == .link || name == .button, text: item.name)) }
            for (place, id) in slot.extras.enumerated() where before?.extras[place] != item.extras[place] {
                writes.append(Write(id: id, isLabel: false, text: item.extras[place]))
            }
            if let id = slot.heading, let heading = item.heading, before?.heading != heading { writes.append(Write(id: id, isLabel: true, text: heading)) }
            if let title = titles[sectionOf[index]], before?.section != item.section {
                writes.append(Write(id: title, isLabel: false, text: item.section))
            }
            return writes
        }
    }

    static func apply(_ writes: [Write], to state: inout FakeApp.State) {
        for write in writes {
            state.change(write.id) { if write.isLabel { $0.attributes.label = write.text } else { $0.value = .text(write.text) } }
        }
    }

    func element(_ aim: Aim, in slot: Int) -> Int32? {
        switch aim {
        case .delete: slots[slot].delete
        case .name: slots[slot].name
        case .item: slots[slot].item
        case .type: name == .field ? slots[slot].name : nil
        }
    }

    func slot(of element: Int32) -> Int? { slots.firstIndex { $0.all.contains(element) } }
}

@Suite struct RandomListTests {
    static let lists = 5000

    private struct Tally: Sendable {
        var tried = 0
        /// Changes that came during the last look and not after it.
        var during = 0
        var acted = 0
        var violations: [String: (count: Int, example: String)] = [:]
        var kept: [String: (kept: Int, of: Int)] = [:]
        var buttons: [String: (kept: Int, of: Int)] = [:]
        /// Only the heading beside the item changed.
        var underOtherHeading = 0
        /// The items are scroll areas or the like, which the driver does not compare.
        var inBoxes = 0

        /// With what came of lists after these.
        mutating func add(_ later: Tally) {
            tried += later.tried
            during += later.during
            acted += later.acted
            underOtherHeading += later.underOtherHeading
            inBoxes += later.inBoxes
            violations.merge(later.violations) { ($0.count + $1.count, $0.example) }
            kept.merge(later.kept) { ($0.kept + $1.kept, $0.of + $1.of) }
            buttons.merge(later.buttons) { ($0.kept + $1.kept, $0.of + $1.of) }
        }
    }

    /// No list depends on another one, because each comes from its own seed. So parts of them run at once, and
    /// what came of them is returned in the order of the seeds, as if they had run one after another.
    private func inParts<Part: Sendable>(_ body: @escaping @Sendable (Range<Int>) async throws -> Part) async throws -> [Part] {
        let parts = stride(from: 0, to: Self.lists, by: 25).map { $0..<min($0 + 25, Self.lists) }
        return try await withThrowingTaskGroup(of: (Int, Part).self) { group in
            var done: [Int: Part] = [:]
            for (index, seeds) in parts.enumerated() {
                if index >= ProcessInfo.processInfo.activeProcessorCount, let (earlier, part) = try await group.next() { done[earlier] = part }
                group.addTask { (index, try await body(seeds)) }
            }
            for try await (index, part) in group { done[index] = part }
            return parts.indices.map { done[$0]! }
        }
    }

    /// References of all elements of the window by the number of the element.
    private func references(_ harness: Harness) async throws -> [Int32: ElementRef] {
        _ = try await harness.observe()
        return harness.app.change { Array($0.elements.keys) }.reduce(into: [:]) { found, id in
            found[id] = harness.driver.references.reference(to: FakeApp.element(id), in: FakeApp.leased)
        }
    }

    /// An action reaches the item that was observed or none. Two things are allowed. A change after the
    /// last read of what it changes is not seen, and these reads are few. And the value of a field does
    /// not count when the action is to change it, so before the authorization it may be another one.
    @Test func anActionNeverReachesAnotherItem() async throws {
        let tally = try await inParts(actions).reduce(into: Tally()) { $0.add($1) }
        print("RANDOM LISTS: \(Self.lists) lists, \(tally.tried) actions, \(tally.during) changes during the last look, \(tally.acted) acted, "
            + "\(tally.violations.values.reduce(0) { $0 + $1.count }) reached another item, "
            + "\(tally.underOtherHeading) the same item under another heading, \(tally.inBoxes) another scroll area or the like")
        for (kind, found) in tally.violations.sorted(by: { $0.key < $1.key }) {
            Issue.record("\(found.count) x \(kind); \(found.example)")
        }
        #expect(tally.acted > Self.lists / 2)
        #expect(tally.during > Self.lists / 2)
    }

    private func actions(on seeds: Range<Int>) async throws -> Tally {
        var tally = Tally()
        for seed in seeds {
            for isLate in [false, true] {
                var random = SeededGenerator(state: UInt64(seed))
                let app = FakeApp()
                let calls = SteppedCalls(app)
                let harness = Harness(app: app, calls: calls, windows: calls)
                let list = RandomList(in: app, using: &random)
                var choice = SeededGenerator(state: UInt64(seed) &* 31 &+ (isLate ? 7 : 3))
                let slot = list.slots.indices.randomElement(using: &choice)!
                let aim = RandomList.Aim.allCases.filter { list.element($0, in: slot) != nil }.randomElement(using: &choice)!
                let refs = try await references(harness)
                guard let ref = refs[list.element(aim, in: slot)!] else { continue }
                let condition = Bool.random(using: &choice) ? refs[FakeApp.root].flatMap { Condition(.textPresent, text: "done", within: $0) } : nil
                let intent: Intent = aim == .type ? .typeText("x", into: .element(ref)) : .click(.element(ref), expect: condition)

                let after = list.reused(using: &choice)
                let ticks = Bool.random(using: &choice) ? list.ticks(using: &choice) : []
                let writes = list.writes(from: list.shown, to: after)
                // The number of calls of the last look is not known before, so some come too late.
                let index = Int.random(in: 0..<Int.random(in: 1...150, using: &choice), using: &choice)
                if isLate {
                    harness.validity.during(1) { calls.arm(before: index) { app.change { RandomList.apply(writes + ticks, to: &$0) } } }
                } else {
                    app.change { RandomList.apply(writes + ticks, to: &$0) }
                }
                _ = try await harness.perform(intent)
                tally.tried += 1
                if isLate, index < calls.names.count { tally.during += 1 }
                guard let acted = (app.pressed + app.sets).first, let reached = list.slot(of: acted) else { continue }
                tally.acted += 1
                guard after[reached] != list.shown[slot], !isLate || index < calls.names.count else { continue }
                guard after[reached].withoutHeading != list.shown[slot].withoutHeading else {
                    tally.underOtherHeading += 1
                    continue
                }
                if !isLate, aim == .type {
                    var typed = after[reached]
                    typed.name = list.shown[slot].name
                    if typed.withoutHeading == list.shown[slot].withoutHeading { continue }
                }
                if isLate {
                    let own = Set(list.slots[reached].all + [list.titles[list.sectionOf[reached]] ?? 0])
                    let changed = writes.filter { own.contains($0.id) && $0.id != list.slots[reached].heading }.map { $0.isLabel ? $0.id : -$0.id }
                    let late = calls.read[index...]
                    let section = list.slots.indices.filter { list.sectionOf[$0] == list.sectionOf[reached] }
                    // Side by side, everything beside the button counts as its item.
                    let size = list.isNested || list.shape == .beside ? section.reduce(4) { $0 + list.slots[$1].all.count } : own.count
                    if late.allSatisfy({ !changed.contains($0) }), late.count <= 4 * size + 12 { continue }
                }
                guard !RandomList.boxes.contains(list.itemRole) else {
                    tally.inBoxes += 1
                    continue
                }
                let kind = "\(isLate ? "late" : "early") \(aim) of \(list.shape) \(list.itemRole), name in \(list.name)"
                    + (list.inner.isEmpty ? "" : ", with a list inside") + (list.isTitleField ? ", title in a field" : "")
                    + (list.isUnlike ? ", unlike items" : "") + (list.isNamedByTime ? ", named by a time" : "")
                let example = "seed \(seed): \(list.summary); \(list.shown[slot]) became \(after[reached])"
                    + (isLate ? ", \(calls.names.count - index) calls before the end" : "")
                tally.violations[kind, default: (0, example)].count += 1
            }
        }
        return tally
    }

    /// The button does nothing, and meanwhile a text goes on that changes by itself.
    @Test func aPressThatDoesNothingIsNeverToldAsDone() async throws {
        let parts = try await inParts(deadPresses)
        let tried = parts.reduce(0) { $0 + $1.tried }
        let done = parts.reduce(into: [:]) { $0.merge($1.done, uniquingKeysWith: +) }
        print("DEAD PRESSES: \(tried), told as done: \(done.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\($0.key) \($0.value)" })")
        #expect(done.isEmpty)
        #expect(tried > Self.lists / 10)
    }

    private func deadPresses(on seeds: Range<Int>) async throws -> (tried: Int, done: [RandomList.Ticking: Int]) {
        var tried = 0, done: [RandomList.Ticking: Int] = [:]
        for seed in seeds {
            var random = SeededGenerator(state: UInt64(seed))
            let app = FakeApp()
            let harness = Harness(app: app, calls: app, windows: app)
            let list = RandomList(in: app, using: &random)
            guard let ticking = list.ticking, [.clock, .relative, .progress].contains(ticking),
                  let button = list.slots.compactMap(\.delete).randomElement(using: &random), let ref = try await references(harness)[button]
            else { continue }
            let ticks = list.ticks(using: &random)
            app.change { $0.onPress = { _, state in RandomList.apply(ticks, to: &state) } }
            let result = try await harness.perform(.click(.element(ref)))
            guard app.pressed == [button] else { continue }
            tried += 1
            if result.isVerified { done[ticking, default: 0] += 1 }
        }
        return (tried, done)
    }

    /// Elements that move with their items, as lists that do not reuse them do: a new item on top, one
    /// that goes, another order, and typing into the field beside the list.
    @Test func howOftenAnUnchangedItemLosesItsReference() async throws {
        let tally = try await inParts(lostReferences).reduce(into: Tally()) { $0.add($1) }
        let all = tally.kept.values.reduce((0, 0)) { ($0.0 + $1.kept, $0.1 + $1.of) }
        print("REFERENCES LOST: \(all.1 - all.0) of \(all.1), \(100 * (all.1 - all.0) / all.1) %")
        for (layout, found) in tally.buttons.sorted(by: { $0.key < $1.key }) {
            print("BUTTONS LOST, \(layout): \(found.of - found.kept) of \(found.of), \(100 * (found.of - found.kept) / found.of) %")
        }
        let plain = tally.kept.filter { $0.key.hasSuffix("plain items") }.values.reduce((0, 0)) { ($0.0 + $1.kept, $0.1 + $1.of) }
        print("REFERENCES LOST in plain lists: \(plain.1 - plain.0) of \(plain.1), \(Double(1000 * (plain.1 - plain.0) / plain.1) / 10) %")
        for (kind, found) in tally.kept.sorted(by: { $0.key < $1.key }) {
            print("REFERENCES LOST, \(kind): \(found.of - found.kept) of \(found.of), \(100 * (found.of - found.kept) / found.of) %")
        }
    }

    private func lostReferences(on seeds: Range<Int>) async throws -> Tally {
        var tally = Tally()
        for seed in seeds {
            var random = SeededGenerator(state: UInt64(seed))
            let app = FakeApp()
            let harness = Harness(app: app, calls: app, windows: app)
            let list = RandomList(in: app, using: &random)
            let before = try await references(harness)
            var gone: Int?
            let change = ["new on top", "one removed", "sorted", "typed beside"].randomElement(using: &random)!
            let parent = list.slots[0].parent
            let group = list.slots.indices.filter { list.slots[$0].parent == parent }
            switch change {
            case "new on top":
                let source = list.slots[group[0]]
                app.change { state in
                    func copy(_ id: Int32) -> Int32 {
                        var element = state.elements[id]!
                        element.children = element.children.map(copy)
                        if id == source.name {
                            if element.attributes.label != nil { element.attributes.label = "Zoe" } else { element.value = .text("Zoe") }
                        }
                        state.elements[id + 5000] = element
                        return id + 5000
                    }
                    let new = source.top.map(copy)
                    state.change(parent) { $0.children.insert(contentsOf: new, at: $0.children.firstIndex(of: source.top[0])!) }
                }
            case "one removed":
                guard group.count > 1 else { continue }
                gone = group.randomElement(using: &random)!
                let top = list.slots[gone!].top
                app.change { state in state.change(parent) { $0.children.removeAll(where: top.contains) } }
            case "sorted":
                let order = group.sorted { list.shown[$0].name < list.shown[$1].name }.flatMap { list.slots[$0].top }
                app.change { state in state.change(parent) { $0.children = $0.children.filter { !order.contains($0) } + order } }
            default:
                guard let form = list.form else { continue }
                app.change { state in state.change(form) { $0.value = .text("typed") } }
            }
            let after = try await references(harness)
            let layout = list.hasHeading ? "items under headings" : list.twin != .none ? "beside another list that scrolls\(list.twin == .withButtons ? " and has the same buttons" : "")"
                : RandomList.boxes.contains(list.itemRole) ? "scroll areas and the like as items"
                : RandomList.lists.contains(list.itemRole) ? "lists or tables as items" : list.isNamedByTime ? "named only by a time" : list.shape == .beside ? "texts and buttons side by side"
                : list.isNested ? "lists in items" : list.name == .button ? "named only by buttons"
                : Set(list.shown).count < list.shown.count ? "some items equal" : list.isDeleteOnOne ? "a button in one item only"
                : !list.inner.isEmpty ? "items with a list inside" : list.isUnlike ? "unlike items" : "plain items"
            let kind = "\(change), \(layout)"
            for index in list.slots.indices where index != gone {
                for id in list.slots[index].all {
                    tally.kept[kind, default: (0, 0)].of += 1
                    if before[id] == after[id] { tally.kept[kind]!.kept += 1 }
                    guard id == list.slots[index].delete, !list.hasHeading else { continue }
                    tally.buttons[layout, default: (0, 0)].of += 1
                    if before[id] == after[id] { tally.buttons[layout]!.kept += 1 }
                }
            }
        }
        return tally
    }

    /// Only the texts that change by themselves change while the person decides. The approval is void when
    /// the item is not the one the person was told about any more, or the action ends for it.
    @Test func howManyApprovalsBecomeVoidWhileTimePasses() async throws {
        let sum = try await inParts(approvals).reduce(into: Approvals()) { $0.add($1) }
        let (asked, refused, isInItem) = (sum.asked, sum.refused, sum.isInItem)
        for ticking in RandomList.Ticking.allCases {
            let found = try #require(asked[ticking])
            print("APPROVALS VOID, \(ticking): \(found.void) of \(found.of), \(100 * found.void / found.of) %")
            // What a percentage or a counter says can also tell items apart, so it counts.
            #expect([.percentage, .counter].contains(ticking) || found.void * 20 < found.of)
        }
        print("BUTTONS IN ITEMS: \(isInItem.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
        #expect(isInItem["no"] == 0)
        for (reason, count) in refused.sorted(by: { $0.key < $1.key }) { print("APPROVALS never asked for, \(reason): \(count)") }
    }

    private struct Approvals: Sendable {
        var asked: [RandomList.Ticking: (void: Int, of: Int)] = [:]
        var refused: [String: Int] = [:]
        var isInItem = ["yes": 0, "no": 0, "unknown": 0]

        mutating func add(_ later: Approvals) {
            asked.merge(later.asked) { ($0.void + $1.void, $0.of + $1.of) }
            refused.merge(later.refused, uniquingKeysWith: +)
            isInItem.merge(later.isInItem, uniquingKeysWith: +)
        }
    }

    private func approvals(on seeds: Range<Int>) async throws -> Approvals {
        var approvals = Approvals()
        for seed in seeds {
            var random = SeededGenerator(state: UInt64(seed))
            let app = FakeApp()
            let harness = Harness(app: app, calls: app, windows: app)
            let list = RandomList(in: app, using: &random)
            guard let ticking = list.ticking, let button = list.slots.compactMap(\.delete).randomElement(using: &random),
                  let ref = try await references(harness)[button] else { continue }
            guard let before = try? await harness.signals(ref) else {
                let reason = list.isNamedByTime ? "named only by a time" : list.name == .button ? "named only by buttons"
                    : list.shape == .beside ? "texts and buttons side by side" : "named by a text, link or field"
                approvals.refused[reason, default: 0] += 1
                continue
            }
            approvals.isInItem[before.isInListItem.map { $0 ? "yes" : "no" } ?? "unknown"]! += 1
            let ticks = list.ticks(using: &random)
            app.change { RandomList.apply(ticks, to: &$0) }
            let after = try? await harness.signals(ref)
            _ = try await harness.perform(.click(.element(ref)))
            approvals.asked[ticking, default: (0, 0)].of += 1
            if after != before || app.pressed != [button] { approvals.asked[ticking]!.void += 1 }
        }
        return approvals
    }
}
