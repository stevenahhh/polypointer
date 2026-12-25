import CoreGraphics

/// What an event does to a button or key. The guard reads it from the event, so nobody can press something by
/// calling it a movement.
enum EventKind: Equatable {
    /// A movement with a button down counts as one too.
    case press(HeldInput), release(HeldInput), move, scroll
    /// Tablets, gestures and whatever has no name: nobody knows what they do to the pointer, so they are not posted.
    case unlisted
}

extension CGEvent {
    var kind: EventKind {
        let code = UInt16(truncatingIfNeeded: getIntegerValueField(.keyboardEventKeycode))
        let button = HeldInput.button(UInt32(truncatingIfNeeded: getIntegerValueField(.mouseEventButtonNumber)))
        switch type {
        case .leftMouseDown: return .press(.button(0))
        case .rightMouseDown: return .press(.button(1))
        case .otherMouseDown: return .press(button)
        case .leftMouseUp: return .release(.button(0))
        case .rightMouseUp: return .release(.button(1))
        case .otherMouseUp: return .release(button)
        case .keyDown: return .press(.key(code: code, flags: 0))
        case .keyUp: return .release(.key(code: code, flags: 0))
        case .flagsChanged:
            // A modifier that is not known counts as pressed.
            let isUp = Self.modifiers[code].map { !flags.contains($0) } ?? false
            return isUp ? .release(.key(code: code, flags: 0)) : .press(.key(code: code, flags: 0))
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: return .move
        case .scrollWheel: return .scroll
        default: return .unlisted
        }
    }

    /// Whether it takes the pointer to its place, and with it whatever is held.
    var movesPointer: Bool {
        switch kind {
        case .move, .press(.button): true
        default: false
        }
    }

    /// Otherwise the event would change what the system takes for the state of the hardware.
    var isFromPrivateSource: Bool {
        let shared = [CGEventSourceStateID.combinedSessionState, .hidSystemState].map { Int64($0.rawValue) }
        return !shared.contains(getIntegerValueField(.eventSourceStateID))
    }

    private static let modifiers: [UInt16: CGEventFlags] = [
        54: .maskCommand, 55: .maskCommand, 56: .maskShift, 57: .maskAlphaShift, 58: .maskAlternate, 59: .maskControl,
        60: .maskShift, 61: .maskAlternate, 62: .maskControl, 63: .maskSecondaryFn,
    ]
}

extension HeldInput {
    /// The same button or key, whatever the modifiers.
    func isSame(as other: HeldInput) -> Bool {
        switch (self, other) {
        case (.button(let one), .button(let two)): one == two
        case (.key(let one, _), .key(let two, _)): one == two
        default: false
        }
    }
}
