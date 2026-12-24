public enum KeyModifier: Hashable, Sendable, CaseIterable {
    case command, option, control, shift
}

public struct KeyPress: Hashable, Sendable {
    public let key: String
    public let modifiers: Set<KeyModifier>

    public init(key: String, modifiers: Set<KeyModifier> = []) {
        self.key = key
        self.modifiers = modifiers
    }
}

public enum DragKind: Hashable, Sendable {
    case pointer
    case html5
}

/// What an agent asks a seat to do in its leased window. There is no window field:
/// every intent acts on the seat's lease, so an intent cannot widen it.
public enum Intent: Hashable, Sendable {
    case click(Target, expect: Condition? = nil)
    case hover(Target)
    case typeText(String, into: Target? = nil)
    case pressKey(KeyPress, expect: Condition? = nil)
    case scroll(Target, dx: Double, dy: Double)
    case drag(from: Target, to: Target, kind: DragKind, expect: Condition? = nil)

    public var kind: IntentKind {
        switch self {
        case .click: .click
        case .hover: .hover
        case .typeText: .typeText
        case .pressKey: .pressKey
        case .scroll: .scroll
        case .drag(_, _, let kind, _): kind == .html5 ? .html5Drag : .pointerDrag
        }
    }

    /// Everything the action reaches; nil stands for the focused element.
    public var allTargets: [Target?] {
        switch self {
        case .click(let target, _), .hover(let target), .scroll(let target, _, _): [target]
        case .typeText(_, let target): [target]
        case .pressKey: [nil]
        case .drag(let from, let to, _, _): [from, to]
        }
    }

    /// Where the cursor shows the action; nil when input goes to the focused element.
    public var target: Target? {
        switch self {
        case .click(let target, _), .hover(let target), .scroll(let target, _, _): target
        case .typeText(_, let target): target
        case .pressKey: nil
        case .drag(_, let to, _, _): to
        }
    }
}

/// Descriptions, debug descriptions and mirrors (`dump`) never contain the text of `typeText`.
extension Intent: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var customMirror: Mirror {
        Mirror(self, children: ["kind": kind, "target": target as Any], displayStyle: .enum)
    }

    public var description: String {
        switch self {
        case .typeText(let text, _): "typeText(\(text.count) characters)"
        default: kind.rawValue
        }
    }

    public var debugDescription: String { description }
}

/// The payload-free name of an intent; receipts, prompts and events carry this.
public enum IntentKind: String, Hashable, Sendable, CaseIterable {
    case click, hover, typeText, pressKey, scroll, pointerDrag, html5Drag
}
