import Foundation
import SeatCore
import SystemKit

/// Where the texts are that an approval is for, or a word that saves something. The rating, both looks before the
/// action and the comparison of the engine after a prompt all take them from here.
///
/// 1. In a sheet, a popover, a drawer or a window that is a dialog: everything in it, items included. Of a list
///    that is too long to be read whole only the selected rows count, and as in 3 the ticked ones.
/// 2. In an item outside of those: the item. In a native window also its title and the selected rows of the lists
///    that do not hold the item, because they can say whose it is.
/// 3. Elsewhere in a native window, where much goes on by itself: the title, the selected rows of all lists, and
///    outside of lists the settings and what stands in fields of one line. Of a list with check boxes also the rows
///    that are ticked, because a button beside it can act on all of them; if it is too long to be read whole, the
///    section is unknown. The texts that the prompt shows count in any case. A window without a list, a split view, a scroll area and a page counts whole, like a dialog.
/// 4. In a web page: no text of the page may go or change, and new ones may come. The selected rows of its lists stay
///    the same. A page can claim any role, so its dialogs are not known as such.
///
/// The title counts without brackets that have a digit in them and without " — Edited". A selected row is the
/// element itself with all of its texts, without dates and numbers unless it has nothing else. For a button that
/// only sends, its first text is enough, because the list of a chat shows the last message. Ticked rows count for it as
/// for any button, because Send, Share and Forward act on them too. No other button is known to do nothing that cannot be undone. A ticked row is its check box with the texts
/// that a selected row has.
///
/// Names of buttons, texts that change by themselves and the value of a field that is the target never count, and a
/// slider only in a dialog, because one shows how far a song has come.
///
/// What goes unnoticed, all of it named so that nobody takes it for covered:
/// - in a native window outside of dialogs: the text of a mail or document in a text area; a heading that is neither
///   in the prompt nor in the title nor in a selected or ticked row; a slider; other settings than check boxes in the
///   rows of a list; check boxes in other rows for a button that is in an item itself, or when no row that was read
///   has one; a number in brackets in the title, such as "Report (2)" that becomes "Report (3)";
/// - in a selected or ticked row: a date or a number beside another text; for a button that sends, everything but the
///   first text;
/// - in a web page: two texts that change places, a slider, and that a text came;
/// - in a list of a dialog that is too long to be read: every row that is neither selected nor ticked;
/// - everywhere: the value of a secure field, which is never read.
///
/// What ends a right approval all the same: "General, 12 unread" as one label of the selected row; a last message in
/// the selected row, unless the button sends; the own row of a download that goes on; in a page a counter, "0:42 /
/// 4:56", and "is typing" that goes away.
struct Section: Sendable {
    enum Place: Sendable {
        case whole(AXElement)
        /// The texts of the item are compared as the evidence of the target, which is all of it.
        case parts(item: [String], window: AXElement?, lists: [AXElement], settings: [AXElement])
        case page(AXElement, lists: [AXElement])
        /// Not everything was read that would have to be.
        case unknown
    }

    let place: Place
    /// Whether the target is a button that only sends.
    let isSending: Bool
    /// Lists beside the target whose ticked rows count.
    var boxed: [AXElement]

    /// What a person sets with them does not change by itself.
    static let settingRoles: Set<String> = ["AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXSwitch", "AXIncrementor"]
    static let boxRoles: Set<String> = ["AXCheckBox", "AXSwitch"]

    /// Stands in a compared text for a name that the app answers with kAXErrorFailure. It is no name and not the lack of one, so a flip
    /// between the two ends an approval. A visible text cannot hold it: it starts with a character that no one can see.
    static let unansweredName = "\u{0}name not answered"
    /// Of one line, unlike a text area, in which logs and chats write.
    static let lineRoles: Set<String> = ["AXTextField", "AXComboBox"]

    /// The rating asks about both, but it does not tell what deletes from what sends. So only these whole names count.
    /// Left out are Submit, 제출 and 등록, which in a form can place an order or register a card or an account, and
    /// Comment, which is also the name of a tool.
    private static let sending: Set<String> = [
        "send", "send now", "send message", "send email", "send reply", "reply", "reply all", "forward", "post", "post comment", "publish", "share",
        "보내기", "지금 보내기", "전송", "전송하기", "메시지 보내기", "메일 보내기", "답장", "답장하기", "답장 보내기", "전체 답장", "댓글 등록", "게시", "게시하기", "발행", "공유", "공유하기",
    ]

    /// Not with a number either: "Send 500" can be an amount of money whose currency stands elsewhere.
    static func onlySends(_ name: String) -> Bool {
        let amounts: Set<Unicode.GeneralCategory> = [.currencySymbol, .decimalNumber, .letterNumber, .otherNumber]
        guard !name.unicodeScalars.contains(where: { amounts.contains($0.properties.generalCategory) }) else { return false }
        return sending.contains(name.precomposedStringWithCanonicalMapping.lowercased().filter { $0.isLetter || $0 == " " }.trimmingCharacters(in: .whitespaces))
    }

    static func title(_ title: String) -> String {
        title.replacing(#/\s*[(\[][^()\[\]]*\d[^()\[\]]*[)\]]/#, with: "").replacing(#/\s*—\s*(Edited|편집됨)\s*$/#, with: "")
    }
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
    private static let triedRows = 3

    func section(of index: Int, in outline: TreeOutline, isInWebContent: Bool?) throws(AXCallFailure) -> Section {
        let window = try calls.attributes(of: outline.tree.nodes[0].element)
        var section = outline.section(
            of: index, isInWebContent: isInWebContent, isInDialogWindow: ["AXDialog", "AXSystemDialog"].contains(window.subrole))
        var boxed: [AXElement] = []
        for list in section.boxed { if try holdsBoxes(list, in: outline.tree) { boxed.append(list) } }
        section.boxed = boxed
        return section
    }

    /// The limit for a window can cut off the insides of all rows of a long list. Then a few rows are read by themselves.
    private func holdsBoxes(_ list: AXElement, in tree: WindowTree) throws(AXCallFailure) -> Bool {
        guard let top = tree.nodes.firstIndex(where: { $0.element == list }) else { return false }
        if !tree.boxes(of: top).isEmpty { return true }
        let areRead = tree.areRead, rows = tree.childIndices[top]
        guard !areRead[top] else { return false }
        let unread = rows.isEmpty
            ? try calls.children(of: list, limit: Self.triedRows).elements
            : rows.filter { !areRead[$0] }.prefix(Self.triedRows).map { tree.nodes[$0].element }
        for row in unread {
            let inside = try readTree(row, limits: WindowTree.Limits(elements: 100))
            if inside.contents.contains(where: { Section.boxRoles.contains($0.role) }) { return true }
        }
        return false
    }

    /// The texts of the section in `tree`, a look at the whole window, or as they are now. The selected rows are always
    /// asked for, because the tree has only the first ones of a long list. Nil when not all of it was read.
    func texts(of section: Section, target: AXElement, in tree: WindowTree? = nil) throws -> SectionTexts? {
        func content(_ element: AXElement) throws -> NodeContent {
            try tree?.nodes.first { $0.element == element }?.content ?? calls.describe(element).content
        }
        func all(below element: AXElement, inDialog: Bool) throws -> (texts: [String], cut: [AXElement], tree: WindowTree)? {
            if let tree, let top = tree.nodes.firstIndex(where: { $0.element == element }), tree.isRead(below: top) {
                return tree.sectionTexts(below: top, target: target, inDialog: inDialog).map { ($0.texts, $0.cut, tree) }
            }
            // The limits for a window can cut off what is read whole by itself, as it is right before the action.
            let own = try readTree(element)
            guard own.end != .time else { throw Problem.tooLarge }
            return own.sectionTexts(below: 0, target: target, inDialog: inDialog).map { ($0.texts, $0.cut, own) }
        }
        func set(_ settings: [AXElement]) throws -> [String]? {
            let texts = try settings.map { try content($0).setting }
            return texts.contains(nil) ? nil : texts.compactMap(\.self)
        }

        func rows(of lists: [AXElement]) throws -> [String]? {
            var found: [String] = []
            for list in lists {
                guard let rows = try selectedRows(of: list, isSending: section.isSending) else { return nil }
                found += rows
            }
            return found
        }
        func ticks(in lists: [AXElement]) throws -> [String]? {
            var found: [String] = []
            for list in lists {
                guard let rows = try tickedRows(of: list, in: tree) else { return nil }
                found += rows
            }
            return found
        }

        switch section.place {
        case .unknown: return nil
        case .whole(let element):
            guard let (texts, lists, whole) = try all(below: element, inDialog: true), let rows = try rows(of: lists),
                  let ticks = try ticks(in: lists.filter { try holdsBoxes($0, in: whole) })
            else { return nil }
            return SectionTexts(fixed: texts + rows + ticks)
        case .page(let element, let lists):
            guard let (texts, _, _) = try all(below: element, inDialog: false), let rows = try rows(of: lists) else { return nil }
            return SectionTexts(fixed: rows, kept: texts)
        case .parts(let item, let window, let lists, let settings):
            let title = try window.map(content)
            guard title?.unread.contains(.label) != true, let set = try set(settings), let rows = try rows(of: lists),
                  let ticks = try ticks(in: section.boxed)
            else { return nil }
            return SectionTexts(fixed: item + [Section.title(title?.name ?? "")] + rows + ticks + set)
        }
    }

    /// One text for each selected row. See `Section`.
    private func selectedRows(of list: AXElement, isSending: Bool) throws -> [String]? {
        let rows = try calls.selectedRows(of: list, limit: Self.mostSelectedRows + 1)
        guard rows.count <= Self.mostSelectedRows else { return nil }
        var found: [String] = []
        for row in rows {
            let tree = try readTree(row, limits: WindowTree.Limits(elements: 100))
            guard tree.end != .time else { throw Problem.tooLarge }
            guard tree.end == .complete, tree.contents.allSatisfy({ $0.unread.isDisjoint(with: [.label, .value]) }) else { return nil }
            let texts = tree.readingOrder.map { tree.nodes[$0].content }.rowTexts(onlyFirst: isSending)
            found.append(([String(row.hashValue)] + texts).joined(separator: "\n"))
        }
        return found
    }

    /// One text for each ticked check box in the rows of the list, in no order of the list. Nil when not all of the
    /// list was read, because the rest can have ticked ones.
    private func tickedRows(of list: AXElement, in tree: WindowTree?) throws -> [String]? {
        if let tree, let top = tree.nodes.firstIndex(where: { $0.element == list }), tree.isRead(below: top) { return tree.ticks(of: top) }
        let own = try readTree(list)
        guard own.end != .time else { throw Problem.tooLarge }
        return own.end == .complete ? own.ticks(of: 0) : nil
    }
}

private extension [NodeContent] {
    /// What names a row: its texts without dates and numbers, unless it has nothing else.
    func rowTexts(onlyFirst: Bool) -> [String] {
        let all = flatMap { TreeOutline.texts(of: $0) }.filter { $0.kind != .control }.map(\.text)
        // The marks are no names: they neither take the first place nor stand for a row that has only numbers.
        let marks = filter { $0.unanswered.contains(.label) }.map { _ in Section.unansweredName }
        let names = all.filter { !PassingText.isDateOrNumber($0) }
        return (names.isEmpty ? all : onlyFirst ? Array<String>(names.prefix(1)) : names) + marks
    }
}

private extension WindowTree {
    /// The check boxes in the rows of this list, and not of a list in it.
    func boxes(of list: Int) -> [Int] {
        nodes.indices.filter { index in
            guard Section.boxRoles.contains(nodes[index].content.role) else { return false }
            var parent = nodes[index].parent
            while let next = parent, !TreeOutline.listRoles.contains(nodes[next].content.role) { parent = nodes[next].parent }
            return parent == list
        }
    }

    /// Nil when a check box or a text beside a ticked one was not read.
    func ticks(of list: Int) -> [String]? {
        let children = childIndices
        var found: [String] = []
        for box in boxes(of: list) {
            guard let setting = nodes[box].content.setting else { return nil }
            guard let value = nodes[box].content.value, value != .number(0) else { continue }
            var row = box
            while let parent = nodes[row].parent, parent != list { row = parent }
            var contents: [NodeContent] = [], open = [row]
            while let index = open.popLast() {
                contents.append(nodes[index].content)
                open += children[index].reversed()
            }
            guard contents.allSatisfy({ $0.unread.isDisjoint(with: [.label, .value]) }) else { return nil }
            found.append(([String(nodes[box].element.hashValue), setting] + contents.rowTexts(onlyFirst: false)).joined(separator: "\n"))
        }
        return found.sorted()
    }

    /// Of each element, whether everything in it was read.
    var areRead: [Bool] {
        var areRead = nodes.map(\.isWhole)
        for index in nodes.indices.reversed() where !areRead[index] { if let parent = nodes[index].parent { areRead[parent] = false } }
        return areRead
    }

    func isRead(below top: Int) -> Bool { areRead[top] }

    /// With the lists of a dialog that were cut off, whose rows are not among the texts. Nil when anything else was
    /// not read.
    func sectionTexts(below top: Int, target: AXElement, inDialog: Bool) -> (texts: [String], cut: [AXElement])? {
        let children = childIndices, areRead = areRead
        var found: [String] = [], cut: [AXElement] = [], open = [top]
        while let index = open.popLast() {
            let node = nodes[index], content = node.content
            if inDialog, !areRead[index], TreeOutline.listRoles.contains(content.role) {
                cut.append(node.element)
                continue
            }
            let isField = AccessibilityDriver.textRoles.contains(content.role), isSecure = content.isSecure
            let isSetting = Section.settingRoles.contains(content.role) || inDialog && content.role == "AXSlider"
            guard isField || isSetting || isSecure || !TreeOutline.controlRoles.contains(content.role) else { continue }
            let isLeftOut = isField && node.element == target
            guard node.isWhole, !content.unread.contains(.label), isLeftOut || !content.unread.contains(.value) else { return nil }
            if isSetting || isField || isSecure {
                found.append([content.name, isLeftOut || isSecure ? "" : content.value?.string ?? ""].joined(separator: "\n"))
            } else {
                found += TreeOutline.texts(of: content).map(\.text) + (content.unanswered.contains(.label) ? [Section.unansweredName] : [])
            }
            if !isField, !isSecure { open += children[index].reversed() }
        }
        return (found, cut)
    }
}

private extension NodeContent {
    /// The name and what it is set to. Nil when one of them was not read.
    var setting: String? { unread.isDisjoint(with: [.label, .value]) ? [name, value?.string ?? ""].joined(separator: "\n") : nil }

    /// The name, or the mark of a name that the app does not answer, which is not the same as none.
    var name: String { label ?? (unanswered.contains(.label) ? Section.unansweredName : "") }
}
