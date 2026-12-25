import CoreGraphics
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit

/// What the risk classifier needs to know about the target of an action, as far as accessibility
/// says it. It never says whether a control submits a form, whether a form sends or only searches, or
/// whether it is about a payment; treat those as unknown.
public struct TargetSignals: Hashable, Sendable {
    public let role: String
    /// Nil when the element has no name, such as a button with only an icon.
    public let label: String?
    /// The static text shown inside the element. Empty when there is none, which does not mean that nothing
    /// is shown: many controls draw their label without saying so. Nil when not all of it was read, or when a name in it is not answered.
    public let visibleText: String?
    /// The texts that tell a person which item the target belongs to. They are part of what is compared
    /// before an action: it is not performed when they are not the ones last given here. They stand for the
    /// texts of its `Section` too, and are unknown when not all of those could be read.
    /// What they show of a field is in `TreeOutline.shown`.
    public let surroundings: Surroundings
    /// The same with the values of fields that may not be secret, for a target that sends something.
    public let surroundingsWithValues: Surroundings
    /// Whether the target is, or belongs to, an item of a list. Nil when that cannot be told.
    public let isInListItem: Bool?
    /// Whether the target stands in a dialog, sheet, popover or toolbar, or is the button that closes the
    /// window. Nil when that cannot be told, and always unless `isInWebContent` is false: a page can claim
    /// any role.
    public let isInDialogOrBar: Bool?
    /// Whether web content is around the target. False only when every element from the target up to the
    /// window was read, and nil when that did not succeed. It is compared before an action too. An app that
    /// shows a page without any `AXWebArea` cannot be told from a native one here.
    public let isInWebContent: Bool?
    public let isSecure: Bool
    /// Text can be inserted here without a key press: the text can be set, the element offers no press
    /// action, and no web content is around it. False also when any of this is not known.
    public let takesInsertedText: Bool
    /// Return would press it.
    public let isDefaultButton: Bool
    /// Of the sheet or window the element is in: what it shows and its name, both when they differ. Nil when there
    /// is no such button, when it has neither, or when not all that it shows was read.
    public let defaultButtonLabel: String?
    /// It is inside a form, or beside a field for text.
    public let isInForm: Bool
    /// Whether there is a secure text field in the marked form around the element or, without one, in
    /// its window. Nil when not everything could be read.
    public let asksPassword: Bool?
    /// The same for as long as the element is the same one, in the same place, with the same role
    /// and label and, in a list, the same texts in its row. It contains no content of the window.
    public let identity: String
}

/// Labels and texts are the user's content. Descriptions and mirrors leave them out.
extension TargetSignals: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var customMirror: Mirror { Mirror(self, children: ["role": role, "identity": identity], displayStyle: .struct) }
    public var description: String { "\(role)(\(identity))" }
    public var debugDescription: String { description }
}

extension AccessibilityDriver {
    /// What an action on `target` would reach now, or the focused element when `target` is nil. The
    /// classifier asks before each prompt and again after it.
    ///
    /// For a point and for the focus the app is asked, and its answer counts only when the latest
    /// observation shows that element and it is still the same. Everything else throws
    /// `staleElement`: another window of the app that covers the point, an element that was not
    /// observed, and a focus in another window, which is the rule for a window behind the human's.
    public func signals(for target: Target?, in window: WindowRef) async throws(AXPerceptionError) -> TargetSignals {
        try await perceive(window) { [self] root in
            let ref = try reference(for: target, in: window, root: root)
            guard let found = references.find(ref, in: window) else { throw Problem.stale }
            let (outline, index) = try checkFingerprint(found, in: readTree(root))
            let surroundings = outline.surroundings(of: index)
            let content = try check(found, root: root, evidence: outline.evidence(of: index, withTold: false))
            try requireOutsideOfTabBar(found)
            let isInWebContent = isInWebContent(found)
            let section = try texts(of: section(of: index, in: outline, isInWebContent: isInWebContent), target: found.element, in: outline.tree)
            let shown = outline.shown(around: index, isOutsideOfWeb: isInWebContent == false).map(\.surroundings)
            references.tell(
                Told(surroundings: surroundings, section: section?.fingerprint, shown: shown, isInWebContent: isInWebContent), about: ref)
            let path = try found.path.map { try calls.attributes(of: $0) }
            let form = path.dropLast().lastIndex { $0.subrole == "AXLandmarkForm" }.flatMap { outline.index(of: found.path[$0]) }
            let defaultButton = try defaultButton(around: found)
            return TargetSignals(
                role: content.role, label: content.label, visibleText: try visibleText(of: found.element, content),
                surroundings: section.map { shown[0].including($0.fixed, keeping: $0.kept) } ?? .unknown,
                surroundingsWithValues: section.map { shown[1].including($0.fixed, keeping: $0.kept) } ?? .unknown,
                isInListItem: outline.isInItem(index, isOutsideOfWeb: isInWebContent == false),
                isInDialogOrBar: isInWebContent != false ? nil : Self.isInDialogOrBar(path) { level in
                    outline.index(of: found.path[level]).flatMap { outline.isInItem($0, isOutsideOfWeb: true) } == false
                },
                isInWebContent: isInWebContent, isSecure: content.isSecure,
                takesInsertedText: isInWebContent == false && takesInsertedText(found, content),
                isDefaultButton: defaultButton == found.element,
                defaultButtonLabel: try defaultButton.flatMap(shownName),
                isInForm: try form != nil || isBesideField(found), asksPassword: outline.asksPassword(form ?? 0),
                identity: ref.token
            )
        }
    }

    func reference(for target: Target?, in window: WindowRef, root: AXElement) throws -> ElementRef {
        let element: AXElement?
        switch target {
        case .element(let ref): return ref
        case .point(let point):
            guard let origin = try calls.attributes(of: root).frame?.origin else { throw Problem.stale }
            trail?.reach(.askPoint)
            element = try calls.element(at: CGPoint(x: origin.x + point.x, y: origin.y + point.y), pid: window.pid)
            if let trail { trail.reach(.whatIsThere, role: element.map { (try? calls.attributes(of: $0).role) ?? "no answer" } ?? "nothing") }
        case nil: element = try calls.focusedElement(pid: window.pid)
        }
        guard let element, let ref = references.reference(to: element, in: window), let found = references.find(ref, in: window) else {
            throw Problem.stale
        }
        guard case .point = target else { return ref }
        let content = try check(found, root: root)
        // A click on the text or the icon in a button presses the button.
        guard !content.isSecure, !Self.textRoles.contains(content.role),
              let pressed = try found.path.last(where: { try calls.canPress($0) })
        else { return ref }
        guard let ref = references.reference(to: pressed, in: window) else { throw Problem.stale }
        return ref
    }

    /// `path` leads from the window to the target, outside of web content. A toolbar counts when
    /// `isOutsideOfItems` is true for its place in the path: a card can have one too.
    static func isInDialogOrBar(_ path: [AXAttributes], isOutsideOfItems: (Int) -> Bool) -> Bool? {
        let isProven = path.indices.dropLast().contains { index in
            switch path[index].role {
            case "AXSheet", "AXPopover": true
            case "AXToolbar": isOutsideOfItems(index)
            case "AXWindow": ["AXDialog", "AXSystemDialog"].contains(path[index].subrole)
            default: false
            }
        }
        if isProven { return true }
        guard let target = path.last else { return nil }
        // The buttons of the title bar are directly in the window.
        if path.count == 2, target.role == "AXButton", target.subrole == "AXCloseButton" { return true }
        // An element that did not tell its subrole reads as secure without one.
        return [path[0], target].contains { $0.isSecure && $0.subrole == nil } ? nil : false
    }

    /// Looks at the path from the window down and at the parents from the target up, because an app can
    /// leave the web area out of either.
    func isInWebContent(_ target: Referenced) -> Bool? {
        for element in target.path {
            guard let found = try? calls.attributes(of: element) else { return nil }
            if found.role == "AXWebArea" { return true }
        }
        var next: AXElement? = target.element
        for _ in 0...limits.depth {
            guard let element = next, let found = try? calls.attributes(of: element) else { return nil }
            if found.role == "AXWebArea" { return true }
            if element == target.window { return false }
            next = try? calls.element(.parent, of: element)
        }
        return nil
    }

    private func takesInsertedText(_ target: Referenced, _ content: NodeContent) -> Bool {
        guard Self.textRoles.contains(content.role), content.isEnabled, !content.unread.contains(.isEnabled) else { return false }
        do {
            return try calls.canSet(.value, of: target.element) && !calls.canPress(target.element)
        } catch {
            return false
        }
    }

    private func shownName(of button: AXElement) throws -> String? {
        let content = try calls.describe(button).content
        guard !content.unread.contains(.label), !content.unanswered.contains(.label) else { throw Problem.noAnswer }
        guard let shown = try visibleText(of: button, content) else { return nil }
        let names = [shown, content.label ?? ""].filter { !$0.allSatisfy(\.isWhitespace) }
        return names.isEmpty ? nil : names[0] == names.last ? names[0] : names.joined(separator: " / ")
    }

    private func defaultButton(around target: Referenced) throws -> AXElement? {
        for element in target.path.reversed() {
            if let button = try calls.element(.defaultButton, of: element) { return button }
        }
        return nil
    }

    /// What a text field shows was typed into it and does not name it.
    private func visibleText(of element: AXElement, _ content: NodeContent) throws -> String? {
        guard !content.isSecure, !Self.textRoles.contains(content.role) else { return "" }
        let tree = try readTree(element, limits: WindowTree.Limits(elements: 50))
        // A name that the app does not answer may hold what the element shows, so it is not known either.
        guard tree.end == .complete, tree.contents.allSatisfy({ $0.unread.union($0.unanswered).isDisjoint(with: [.label, .value]) }) else { return nil }
        let texts = tree.readingOrder.map { tree.nodes[$0].content }.filter { $0.role == "AXStaticText" }
            .compactMap { $0.value?.string ?? $0.label }.filter { !$0.isEmpty }
        return texts.joined(separator: " ")
    }

    private func isBesideField(_ target: Referenced) throws -> Bool {
        guard let parent = target.path.dropLast().last else { return false }
        return try calls.children(of: parent, limit: limits.childrenPerElement).elements.contains { sibling in
            guard sibling != target.element, let found = try calls.attributesUnlessGone(of: sibling) else { return false }
            return found.isSecure || Self.textRoles.contains(found.role)
        }
    }
}
