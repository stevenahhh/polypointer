import SeatCore
import SystemKit

/// Where the texts are that an approval is for, or a word that saves something. The rating, both looks before the
/// action and the comparison of the engine after a prompt all take them from here.
///
/// 1. In a sheet, a popover, a drawer or a window that is a dialog: everything in it, items included.
/// 2. In an item outside of those: the item.
/// 3. Elsewhere in a native window, where much goes on by itself: the title of the window without a number in
///    brackets, the selected rows of all lists without dates and bare numbers, and the settings in the same
///    toolbar, scroll area or part of a split view. The texts that the prompt shows count in any case. A window
///    without a list, a split view, a scroll area and a page counts whole, like a dialog.
/// 4. In a web page: no text of the page may go or change, and new ones may come. A page can claim any role, so its
///    dialogs are not known as such.
///
/// Names of buttons, texts that change by themselves and the value of a field that is the target never count.
///
/// Given up are: in a native window a heading that is neither shown in the prompt nor in the title nor in a selected
/// row; settings in rows of a long list that were not read; and the value of a secure field, which is never read.
enum Section: Sendable {
    case whole(AXElement)
    /// The texts are compared as the evidence of the target, which is all of its item.
    case item([String], settings: [AXElement])
    case pane(window: AXElement, lists: [AXElement], settings: [AXElement])
    case page(AXElement)
    /// Not everything was read that would have to be.
    case unknown

    /// What a person sets with them does not change by itself.
    static let settingRoles: Set<String> = ["AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXSwitch", "AXSlider", "AXIncrementor"]
}

/// The texts of a section. The prompt does not show them.
struct SectionTexts: Sendable {
    /// They must stay the same.
    var fixed: [String] = []
    /// None of them may go.
    var kept: [String] = []

    /// Holds no text.
    var fingerprint: Surroundings { Surroundings.none.including(fixed, keeping: kept) }
}

extension AccessibilityDriver {
    /// More of them are not read, and then the section is unknown.
    static let mostSelectedRows = 50

    func section(of index: Int, in outline: TreeOutline, isInWebContent: Bool?) throws(AXCallFailure) -> Section {
        let window = try calls.attributes(of: outline.tree.nodes[0].element)
        return outline.section(of: index, isInWebContent: isInWebContent, isInDialogWindow: ["AXDialog", "AXSystemDialog"].contains(window.subrole))
    }

    /// The texts of the section in `tree`, a look at the whole window, or as they are now. The selected rows are always
    /// asked for, because the tree has only the first ones of a long list. Nil when not all of it was read.
    func texts(of section: Section, target: AXElement, in tree: WindowTree? = nil) throws -> SectionTexts? {
        func content(_ element: AXElement) throws -> NodeContent {
            try tree?.nodes.first { $0.element == element }?.content ?? calls.describe(element).content
        }
        func all(below element: AXElement) throws -> [String]? {
            let tree = try tree ?? readTree(element)
            guard tree.end != .time else { throw Problem.tooLarge }
            return tree.nodes.firstIndex { $0.element == element }.flatMap { tree.sectionTexts(below: $0, target: target) }
        }
        func set(_ settings: [AXElement]) throws -> [String]? {
            let texts = try settings.map { try content($0).setting }
            return texts.contains(nil) ? nil : texts.compactMap(\.self)
        }

        switch section {
        case .unknown: return nil
        case .whole(let element): return try all(below: element).map { SectionTexts(fixed: $0) }
        case .page(let element): return try all(below: element).map { SectionTexts(kept: $0) }
        case .item(let texts, let settings): return try set(settings).map { SectionTexts(fixed: texts + $0) }
        case .pane(let window, let lists, let settings):
            let shown = try content(window)
            guard !shown.unread.contains(.label), let settings = try set(settings) else { return nil }
            var texts = [(shown.label ?? "").replacing(#/\s*\(\d+\)\s*/#, with: "")]
            for list in lists {
                guard let rows = try selectedRows(of: list) else { return nil }
                texts += rows
            }
            return SectionTexts(fixed: texts + settings)
        }
    }

    /// One text for each selected row, without dates and bare numbers.
    private func selectedRows(of list: AXElement) throws -> [String]? {
        let rows = try calls.selectedRows(of: list, limit: Self.mostSelectedRows + 1)
        guard rows.count <= Self.mostSelectedRows else { return nil }
        var found: [String] = []
        for row in rows {
            let tree = try readTree(row, limits: WindowTree.Limits(elements: 100))
            guard tree.end != .time else { throw Problem.tooLarge }
            guard tree.end == .complete, tree.contents.allSatisfy({ $0.unread.isDisjoint(with: [.label, .value]) }) else { return nil }
            let texts = tree.readingOrder.flatMap { TreeOutline.texts(of: tree.nodes[$0].content) }
            found.append(texts.filter { $0.kind == .text && !PassingText.isDateOrNumber($0.text) }.map(\.text).joined(separator: "\n"))
        }
        return found
    }
}

private extension WindowTree {
    /// Nil when not all of it was read.
    func sectionTexts(below top: Int, target: AXElement) -> [String]? {
        let children = childIndices
        var found: [String] = [], open = [top]
        while let index = open.popLast() {
            let node = nodes[index], content = node.content
            let isField = AccessibilityDriver.textRoles.contains(content.role), isSetting = Section.settingRoles.contains(content.role)
            let isSecure = content.isSecure
            guard isField || isSetting || isSecure || !TreeOutline.controlRoles.contains(content.role) else { continue }
            let isLeftOut = isField && node.element == target
            guard node.isWhole, !content.unread.contains(.label), isLeftOut || !content.unread.contains(.value) else { return nil }
            if isSetting || isField || isSecure {
                found.append([content.label ?? "", isLeftOut || isSecure ? "" : content.value?.string ?? ""].joined(separator: "\n"))
            } else {
                found += TreeOutline.texts(of: content).map(\.text)
            }
            if !isField, !isSecure { open += children[index].reversed() }
        }
        return found
    }
}

private extension NodeContent {
    /// The name and what it is set to. Nil when one of them was not read.
    var setting: String? { unread.isDisjoint(with: [.label, .value]) ? [label ?? "", value?.string ?? ""].joined(separator: "\n") : nil }
}
