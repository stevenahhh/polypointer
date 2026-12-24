import Foundation
import SeatCore

/// Rates an action by the element it would reach. Only what is known to be harmless is safe; the
/// engine asks the human about everything else and adds the risk the agent declares.
public struct ElementRiskClassifier: RiskClassifier {
    private let resolver: any RiskTargetResolving

    public init(resolver: any RiskTargetResolving) { self.resolver = resolver }

    public func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        func resolve(_ target: Target?) async -> RiskTarget? { await resolver.resolve(target, in: context.window) }

        switch intent {
        case .hover(let target), .scroll(let target, _, _):
            let found = await resolve(target)
            return RiskAssessment(level: .safe, label: found?.shownName, identity: found?.identity)
        case .click(let target, _):
            let found = await resolve(target)
            return RiskAssessment(level: found?.clickLevel ?? .risky, label: found?.shownName, identity: found?.identity)
        case .typeText(let text, let target):
            let found = await resolve(target)
            let presses = text.unicodeScalars.contains { CharacterSet.controlCharacters.union(.newlines).contains($0) }
            return RiskAssessment(
                level: presses ? .risky : found?.typingLevel ?? .risky,
                label: Self.join([presses ? "↩" : nil, found?.shownName], " · "), identity: found?.identity
            )
        case .pressKey(let press, _):
            let found = await resolve(nil)
            let isReturn = press.isReturn
            return RiskAssessment(
                level: press.level(on: found),
                label: Self.join([press.shownName, found?.shownName, isReturn ? found?.form?.defaultButtonLabel : nil], " · "),
                identity: found?.identity
            )
        case .drag(let from, let to, _, _):
            guard let source = await resolve(from), let end = await resolve(to) else { return RiskAssessment(level: .risky) }
            return RiskAssessment(
                level: source.saysRisky || end.saysRisky ? .risky : .unclassified,
                label: Self.join([source.shownName ?? source.role, end.shownName ?? end.role], " → "),
                identity: "\(source.identity.utf8.count):\(source.identity)\(end.identity)"
            )
        }
    }

    private static func join(_ parts: [String?], _ separator: String) -> String? {
        let known = parts.compactMap(\.self)
        return known.isEmpty ? nil : known.joined(separator: separator)
    }
}

private extension RiskTarget {
    static let textRoles: Set<String> = [
        "textfield", "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField",
    ]
    /// A click only places the caret, opens a list or menu whose entries are rated themselves, or
    /// unfolds something.
    static let harmlessRoles = textRoles.union([
        "combobox", "AXPopUpButton", "AXMenuButton", "AXMenuBarItem", "AXDisclosureTriangle", "AXScrollBar",
    ])
    /// The label describes the whole, not what is under the pointer.
    static let opaqueRoles: Set<String> = ["iframe", "canvas", "AXWebArea", "AXWindow", "AXUnknown"]

    var isText: Bool { Self.textRoles.contains(role) }

    var texts: [String] {
        [visibleText, label].compactMap { $0 }.filter { !$0.allSatisfy(\.isWhitespace) }
    }

    var saysRisky: Bool { texts.contains(where: RiskWords.isRisky) }

    /// Both names when they differ, what the human sees first.
    var shownName: String? {
        guard let first = texts.first, let last = texts.last else { return nil }
        return first == last ? first : "\(first) / \(last)"
    }

    var clickLevel: RiskLevel {
        if Self.opaqueRoles.contains(role) || saysRisky { return .risky }
        if Self.harmlessRoles.contains(role), !submitsForm, !isDefaultButton { return .safe }
        if let form, form.asksPayment || form.asksPassword { return .risky }
        guard !texts.isEmpty, texts.allSatisfy(RiskWords.isSafe) else { return .risky }
        // What a default button agrees to stands in the dialog, not on the button.
        let hasKnownEffect = submitsForm ? form?.posts == false : !isDefaultButton
        return hasKnownEffect ? .safe : .unclassified
    }

    /// Outside of a text field single keys can be commands.
    var typingLevel: RiskLevel {
        guard isText else { return .risky }
        return isSecure ? .unclassified : .safe
    }

    /// Return in a field presses the button of its form. Anywhere else it can press the default button
    /// of a dialog, which is not the focused one, or send a message.
    var returnLevel: RiskLevel {
        guard isText, let form else { return .risky }
        return RiskTarget(
            identity: identity, role: "button", label: form.defaultButtonLabel, visibleText: nil, isSecure: false,
            isDefaultButton: true, submitsForm: true, form: form
        ).clickLevel
    }
}

private extension KeyPress {
    static let navigation: Set<String> = [
        "tab", "escape", "arrowup", "arrowdown", "arrowleft", "arrowright", "home", "end", "pageup", "pagedown",
    ]
    static let safeCommands: Set<String> = ["a", "c", "f", "s"]

    var name: String { key == " " ? "space" : key.lowercased() }

    var isReturn: Bool { ["return", "enter"].contains(name) }

    var shownName: String {
        let symbols: [(KeyModifier, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined() + (key == " " ? "Space" : key)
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
            return target?.typingLevel ?? .risky
        default:
            return .unclassified
        }
    }

    private var isOneVisibleCharacter: Bool {
        key.count == 1 && !key.unicodeScalars.contains { CharacterSet.controlCharacters.union(.newlines).contains($0) }
    }
}
