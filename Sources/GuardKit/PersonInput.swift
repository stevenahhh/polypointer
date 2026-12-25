import AppKit
import Carbon

/// What the person does with the devices right now. It never says which key, only whether.
public protocol PersonInput: Sendable {
    /// Any button, key or modifier. Nil when it is not known, which is the case during secure input.
    var isPressing: Bool? { get }
    /// The same without the buttons.
    var isPressingKey: Bool? { get }
    /// While it is on, no key of the person is seen.
    var isSecureInputOn: Bool { get }
    func holds(_ input: HeldInput) -> Bool
    /// Whether text is being composed, for example a Korean syllable. Nil when it is not known.
    func isComposing() async -> Bool?
}

public struct SystemPersonInput: PersonInput {
    private static let answerTimeout: Float = 0.25

    public init() {}

    public var isSecureInputOn: Bool { IsSecureEventInputEnabled() }

    public var isPressing: Bool? { isPressingKey.map { $0 || (0..<UInt32(32)).contains { holds(.button($0)) } } }

    public var isPressingKey: Bool? {
        guard !isSecureInputOn else { return nil }
        let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn]
        return !CGEventSource.flagsState(.hidSystemState).isDisjoint(with: modifiers)
            || (0..<UInt16(128)).contains { $0 != UInt16(kVK_CapsLock) && holds(.key(code: $0, flags: 0)) }
    }

    public func holds(_ input: HeldInput) -> Bool { SystemReleasingHands().personHolds(input) }

    /// Only an input method composes. With a plain keyboard layout a dead key can be open, which nothing tells;
    /// it stays open during a gesture of the mouse.
    public func isComposing() async -> Bool? {
        guard let usesInputMethod = await Self.usesInputMethod() else { return nil }
        return usesInputMethod ? Self.hasMarkedText() : false
    }

    /// The system wants these calls on the main thread.
    @MainActor private static func usesInputMethod() -> Bool? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let type = TISGetInputSourceProperty(source, kTISPropertyInputSourceType)
        else { return nil }
        return !CFEqual(Unmanaged<CFString>.fromOpaque(type).takeUnretainedValue(), kTISTypeKeyboardLayout)
    }

    /// Asks for the length of the marked text and never for the text.
    private static func hasMarkedText() -> Bool? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, answerTimeout)
        var focused: CFTypeRef?
        switch AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) {
        case .success: break
        case .noValue: return false
        default: return nil
        }
        guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, answerTimeout)
        var value: CFTypeRef?
        let name = NSAccessibility.Attribute.textInputMarkedRangeAttribute.rawValue as CFString
        switch AXUIElementCopyAttributeValue(element, name, &value) {
        case .success: break
        case .noValue: return false
        default: return nil
        }
        var range = CFRange()
        guard let value, CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range.length > 0
    }
}
