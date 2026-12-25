import Foundation
import SeatCore

/// Rates an action by the element it would reach. Only what is known to be harmless is safe; the
/// engine asks the human about everything else and adds the risk the agent declares.
public struct ElementRiskClassifier: RiskClassifier {
    private let resolver: any RiskTargetResolving

    public init(resolver: any RiskTargetResolving) { self.resolver = resolver }

    public func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        await classify(intent, context: context, by: nil)
    }

    /// A click is rated as the riskiest of all controls it sets off. Typing, keys and pointer drags that would
    /// set off several are refused, and so is a click that nobody could judge. All of them are refused when it
    /// is not known what else they set off. Text that accessibility inserts is not: it presses nothing.
    ///
    /// Rates the action for one backend, and for no other. Without a backend any of them may perform it,
    /// so that rating is never lower than the one for any single backend. Label and identity do not
    /// depend on the backend: an approval also covers a fallback, for example from inserted text to key
    /// events, when the prompt would have been the same. A higher level asks again.
    ///
    /// The surroundings never change the level, in either direction. A risky word in them tells what a
    /// dialog or a row is about, not what the control does: Cancel stands beside "Delete account?" too.
    /// Continue and OK beside it ask anyway, because their names are not known as safe.
    public func classify(_ intent: Intent, context: OfferContext, by backend: BackendKind?) async -> RiskAssessment {
        var site: String?, pageLoad: String?
        let rated = await rate(intent, by: backend) { target in
            let found = await resolver.resolve(target, in: context.window)
            if let found, found.site != nil { (site, pageLoad) = (found.site, found.pageLoad) }
            return found
        }
        return RiskAssessment(
            level: rated.level, label: rated.label, names: rated.names, identity: rated.identity, surroundings: rated.surroundings,
            isNotProven: rated.isNotProven, isUnnamed: rated.isUnnamed, saves: rated.saves, refusal: rated.refusal, site: site,
            pageLoad: pageLoad, followsLink: rated.followsLink
        )
    }

    private func rate(
        _ intent: Intent, by backend: BackendKind?, resolve: (Target?) async -> RiskTarget?
    ) async -> RiskAssessment {
        switch intent {
        case .hover(let target), .scroll(let target, _, _):
            let found = await resolve(target)
            return RiskAssessment(level: .safe, label: found?.shownName, identity: found?.approvedIdentity, surroundings: found?.surroundings ?? .unknown)
        case .click(let target, _):
            guard let found = await resolve(target) else { return RiskAssessment(level: .risky) }
            guard found.canBeJudged else { return Self.setsOffOthers }
            return RiskAssessment(
                level: found.pressed.map(\.clickLevel).max() ?? .risky, label: Self.join(found.pressed.map(\.shownName), " + "),
                names: found.others.isEmpty ? [] : found.pressed.compactMap(\.shownName),
                identity: found.pressedIdentity, surroundings: found.pressedSurroundings,
                isNotProven: found.pressed.contains { $0.unproven != nil }, isUnnamed: found.pressed.allSatisfy { $0.shownName == nil }, saves: found.pressed.contains(where: \.saves), followsLink: found.followsLink
            )
        case .typeText(let text, let target):
            let found = await resolve(target)
            let isInserted = backend == .accessibility
            if let found, found.mayReachOthers, !(isInserted && found.alsoActs == nil) { return Self.setsOffOthers }
            let presses = text.unicodeScalars.contains { CharacterSet.controlCharacters.union(.newlines).contains($0) }
            return RiskAssessment(
                level: presses ? .risky : found?.typingLevel(by: backend) ?? .risky,
                label: Self.join([presses ? "↩" : nil, found?.shownName], " · "), identity: found?.approvedIdentity,
                surroundings: found?.told(whenSending: presses && found?.sendsByReturn == true) ?? .unknown,
                isNotProven: found.map { (presses || !isInserted && !$0.isText) && $0.unproven != nil } ?? false,
                isUnnamed: found?.shownName == nil
            )
        case .pressKey(let press, _):
            let found = await resolve(nil)
            if let found, found.mayReachOthers { return Self.setsOffOthers }
            let isReturn = press.isReturn
            return RiskAssessment(
                level: press.level(on: found),
                label: Self.join([press.shownName(in: found), found?.shownName, isReturn ? found?.form?.defaultButtonLabel : nil], " · "),
                identity: found?.approvedIdentity, surroundings: found?.told(whenSending: press.sends(found)) ?? .unknown,
                isNotProven: found.map { (press.presses($0) || press.isCharacter && !$0.isText) && $0.unproven != nil } ?? false,
                isUnnamed: found?.shownName == nil && !(isReturn && found?.form?.defaultButtonLabel != nil),
                saves: press.isSaveCommand || (found.map { press.presses($0) && $0.saves } ?? false)
            )
        case .drag(let from, let to, let kind, _):
            guard let source = await resolve(from), let end = await resolve(to) else { return RiskAssessment(level: .risky) }
            // A pointer that is released where it was pressed clicks.
            if kind == .pointer, source.mayReachOthers || end.mayReachOthers { return Self.setsOffOthers }
            return RiskAssessment(
                level: source.saysRisky || end.saysRisky ? .risky : .unclassified,
                label: Self.join([source.shownName ?? source.role, end.shownName ?? end.role], " → "),
                identity: "\(source.approvedIdentity.utf8.count):\(source.approvedIdentity)\(end.approvedIdentity)",
                surroundings: source.surroundings.joined(with: end.surroundings),
                isNotProven: source.unproven != nil || end.unproven != nil,
                isUnnamed: source.shownName == nil && end.shownName == nil
            )
        }
    }

    /// Nobody is asked about it, however harmless it looks.
    private static let setsOffOthers = RiskAssessment(level: .risky, refusal: .otherControl)

    private static func join(_ parts: [String?], _ separator: String) -> String? {
        let known = parts.compactMap(\.self)
        return known.isEmpty ? nil : known.joined(separator: separator)
    }
}

private extension RiskTarget {
    static let textRoles: Set<String> = ["textfield", "AXTextField", "AXTextArea", "AXSearchField", "AXSecureTextField"]
    /// Roles that stand for one action, which the name tells. Every other role can be a container: its
    /// name tells nothing about what lies under the pointer.
    static let actionRoles: Set<String> = [
        "button", "link", "menuitem", "menuitemcheckbox", "menuitemradio", "tab", "checkbox", "radio", "switch",
        "AXButton", "AXLink", "AXMenuItem", "AXMenuBarItem", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton",
    ]

    /// Roles whose press changes a setting. "Show order history" on one of them can publish the item.
    static let settingRoles: Set<String> = [
        "menuitemcheckbox", "menuitemradio", "checkbox", "radio", "switch", "AXCheckBox", "AXRadioButton",
    ]

    /// The only role that makes anything harmless, so it counts only when the driver vouches for it.
    var isText: Bool { roleOrigin == .native && hasTextRole }

    var hasTextRole: Bool { Self.textRoles.contains(role) }

    /// An approval counts for the element in this role and this form only.
    var approvedIdentity: String {
        let asks = form.map { "\($0.opensAddress) \($0.asksPassword) \($0.asksPayment)" } ?? "no form"
        return "\(role.utf8.count):\(role) \(roleOrigin) \(submitsForm) \(isDefaultButton) \(asks) \(identity)"
    }

    /// Everything a press sets off, the target first.
    var pressed: [RiskTarget] { [self] + others }

    var others: [RiskTarget] { alsoActs ?? [] }

    /// Typing and keys are refused for several controls, and when nobody can tell whether there are others. A
    /// driver that says why it could not prove it leaves that to the person.
    var mayReachOthers: Bool { alsoActs.map { !$0.isEmpty } ?? (unproven == nil) }

    /// Whether a person could judge the press: all it sets off is known or said to be not proven, at most three controls, each with a
    /// name that shows, and none that brings further ones.
    var canBeJudged: Bool {
        guard let alsoActs else { return unproven != nil }
        return alsoActs.isEmpty || (alsoActs.count <= 2 && alsoActs.allSatisfy { $0.alsoActs == [] } && pressed.allSatisfy {
            Surroundings($0.texts) != .none
        })
    }

    /// Of all controls of the press, so an approval of one set never holds for another.
    var pressedIdentity: String {
        guard !others.isEmpty else { return approvedIdentity }
        return pressed.map { "\($0.approvedIdentity.utf8.count):\($0.approvedIdentity)" }.joined()
    }

    /// Around all controls of the press: another one can stand in another row. A card and the button in it often
    /// have the same texts, which are then shown once.
    var pressedSurroundings: Surroundings {
        let isSending = pressed.contains(where: \.sends), all = pressed.map { $0.told(whenSending: isSending) }
        return all.allSatisfy { $0 == all[0] } ? all[0] : .joined(all)
    }

    var texts: [String] {
        [visibleText, label].compactMap { $0 }.filter { !$0.allSatisfy(\.isWhitespace) }
    }

    var saves: Bool { (texts + [form?.defaultButtonLabel].compactMap(\.self)).contains(where: RiskWords.saves) }

    /// Whether a press sends, pays for or deletes something, by the words that also make it risky. A button that is
    /// risky only because nobody knows its name does not count: the values around it would be shown for no reason.
    var sends: Bool { !hasTextRole && saysRisky }

    var sendsByReturn: Bool { sends || form?.defaultButtonLabel.map(RiskWords.isRisky) == true }

    func told(whenSending isSending: Bool) -> Surroundings { isSending ? surroundingsWithValues ?? surroundings : surroundings }

    var saysRisky: Bool { texts.contains(where: RiskWords.isRisky) }

    /// Both names when they differ, what the human sees first.
    var shownName: String? {
        guard let first = texts.first, let last = texts.last else { return nil }
        return first == last ? first : "\(first) / \(last)"
    }

    func isHarmlessHere(_ name: String) -> Bool {
        guard inItem == .no else { return RiskWords.onlyShows(name) && !Self.settingRoles.contains(role) }
        return RiskWords.isSafe(name) && (inDialogOrBar == .yes || !RiskWords.closesOrSaves(name))
    }

    /// Cancel and Close leave the dialog they stand in and send nothing, so neither the fields of the dialog
    /// nor being its default button count against them. A submit button sends the form whatever its name is.
    var onlyLeavesDialog: Bool {
        Self.actionRoles.contains(role) && inDialogOrBar == .yes && inItem == .no && !submitsForm
            && visibleText != nil && !texts.isEmpty && texts.allSatisfy(RiskWords.onlyCloses)
    }

    /// Whether the address or the title of the link says that opening it does something, whatever its name is.
    private var actsWhenOpened: Bool { linkAddress.map(RiskWords.isRiskyAddress) == true || linkTitle.map(RiskWords.actsWhenOpened) == true }

    /// What the address says counts like a risky word, also behind a harmless name.
    var clickLevel: RiskLevel {
        guard !actsWhenOpened else { return .risky }
        return unproven == nil ? provenLevel : max(provenLevel, .unclassified)
    }

    /// A plain link, also in an item, and nothing speaks against it but a name that nobody knows. What makes it risky by its
    /// role, its form or a word that is known, also one that is only risky in an item, keeps its level and asks every time.
    var followsLink: Bool {
        onlyOpensLink && site != nil && pageLoad != nil && role == "link" && roleOrigin == .native && unproven == nil && alsoActs == []
            && inItem != .unknown && inDialogOrBar == .no && form == nil && !submitsForm && !isDefaultButton
            && visibleText != nil && !texts.isEmpty && texts.allSatisfy(isUnknownOrHarmless)
            && surroundings.texts != nil && !actsWhenOpened
    }

    private func isUnknownOrHarmless(_ name: String) -> Bool {
        isHarmlessHere(name) || !(RiskWords.isSafe(name) || RiskWords.isRisky(name) || RiskWords.actsWhenOpened(name) || RiskWords.isAnswer(name))
    }

    private var provenLevel: RiskLevel { followsLink ? min(levelByName, .unclassified) : levelByName }

    private var levelByName: RiskLevel {
        // The click only places the caret. The name tells what to write there, not what the click does.
        if isText, !submitsForm, !isDefaultButton { return .safe }
        if saysRisky { return .risky }
        if onlyLeavesDialog { return .safe }
        if let form, form.asksPayment || form.asksPassword { return .risky }
        // A text that was not read can say what the name does not.
        guard Self.actionRoles.contains(role), visibleText != nil, !texts.isEmpty, texts.allSatisfy(isHarmlessHere) else { return .risky }
        if submitsForm {
            // Then it is no more than a link, and still only these words tell what the address does.
            let onlyOpensAddress = form?.opensAddress ?? false
            return onlyOpensAddress && texts.allSatisfy(RiskWords.maySendForm) ? .safe : .unclassified
        }
        // What a default button agrees to stands in the dialog, not on the button.
        return isDefaultButton ? .unclassified : .safe
    }

    /// Outside of a text field single keys can be commands.
    func typingLevel(by backend: BackendKind?) -> RiskLevel {
        guard isText || (takesInsertedText && hasTextRole && backend == .accessibility) else { return .risky }
        return isSecure || mayBeSecret ? .unclassified : .safe
    }

    /// Return in a field presses the button of its form. Anywhere else it can press the default button
    /// of a dialog, which is not the focused one, or send a message.
    var returnLevel: RiskLevel {
        guard isText, let form else { return .risky }
        return RiskTarget(
            identity: identity, role: "button", roleOrigin: .unknown, takesInsertedText: false,
            label: form.defaultButtonLabel, visibleText: "", surroundings: .none, inItem: inItem,
            inDialogOrBar: inDialogOrBar, isSecure: false,
            isDefaultButton: true, submitsForm: true, form: form, unproven: unproven
        ).clickLevel
    }
}

private extension KeyPress {
    static let shownNames = [
        "return": "Return", "enter": "Enter", "space": "Space", "backspace": "Backspace", "delete": "Delete",
        "tab": "Tab", "escape": "Escape", "arrowup": "ArrowUp", "arrowdown": "ArrowDown", "arrowleft": "ArrowLeft",
        "arrowright": "ArrowRight", "home": "Home", "end": "End", "pageup": "PageUp", "pagedown": "PageDown",
    ]
    static let navigation: Set<String> = [
        "tab", "escape", "arrowup", "arrowdown", "arrowleft", "arrowright", "home", "end", "pageup", "pagedown",
    ]
    static let safeCommands: Set<String> = ["a", "c", "f", "s"]

    var name: String { key == " " ? "space" : key.lowercased() }

    var isReturn: Bool { ["return", "enter"].contains(name) }

    /// Does what the word Save does, but without a control. The letters of other layouts ask in any case.
    var isSaveCommand: Bool { modifiers == [.command] && name == "s" }

    func sends(_ target: RiskTarget?) -> Bool {
        guard let target, presses(target) else { return false }
        return isReturn ? target.sendsByReturn : target.sends
    }

    /// Whether the key presses a control instead of entering a character or moving.
    func presses(_ target: RiskTarget) -> Bool { isReturn || (name == "space" && !target.isText) }

    var isCharacter: Bool { modifiers.isSubset(of: [.shift, .option]) && (name == "space" || isOneVisibleCharacter) }

    /// The agent writes the key, so only a known name or one character is shown.
    /// A character that may be part of a password or a code is not.
    func shownName(in target: RiskTarget?) -> String {
        if let target, isCharacter, target.isSecure || target.mayBeSecret { return "•" }
        let symbols: [(KeyModifier, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined()
            + (Self.shownNames[name] ?? (isOneVisibleCharacter ? key : "?"))
    }

    func level(on target: RiskTarget?) -> RiskLevel {
        let isPlain = modifiers.isEmpty
        let isInText = target?.isText ?? false
        switch name {
        case "return", "enter":
            return isPlain ? target?.returnLevel ?? .risky : .risky
        case "backspace", "delete":
            return isPlain && isInText ? .safe : .risky
        case "d" where modifiers == [.command, .shift]:
            return .risky
        case "space" where isPlain && !isInText:
            return target?.clickLevel ?? .risky
        case _ where Self.navigation.contains(name) && modifiers.isSubset(of: [.shift]):
            return .safe
        case _ where modifiers == [.command] && Self.safeCommands.contains(key):
            return .safe
        case _ where modifiers.isSubset(of: [.shift]) && isInText && (name == "space" || isOneVisibleCharacter):
            return target?.typingLevel(by: nil) ?? .risky
        default:
            return .unclassified
        }
    }

    private var isOneVisibleCharacter: Bool {
        guard let scalar = key.unicodeScalars.first, key.unicodeScalars.count == 1 else { return false }
        return !scalar.properties.isWhitespace && !scalar.properties.isDefaultIgnorableCodePoint
            && !CharacterSet.controlCharacters.contains(scalar)
    }
}
