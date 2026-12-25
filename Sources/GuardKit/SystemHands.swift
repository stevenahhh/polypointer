import CoreGraphics
import SystemKit

/// The only code of the product that posts an event or moves the cursor; a test looks for any other. Events
/// must come from a private source and enter at the session tap: the state of the hardware then stays the
/// person's alone, which `personHolds` relies on.
private enum SystemPost {
    static func post(_ event: CGEvent, in sink: InputSink, tag: Int64) {
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        switch sink {
        case .session: event.post(tap: .cgSessionEventTap)
        case .process(let pid, _, _): event.postToPid(pid)
        }
    }
}

struct SystemReleasingHands: ReleasingHands {
    func personHolds(_ input: HeldInput) -> Bool {
        switch input {
        case .button(let number): CGEventSource.buttonState(.hidSystemState, button: Self.button(number))
        case .key(let code, _): CGEventSource.keyState(.hidSystemState, key: code)
        }
    }

    func processStart(_ pid: Int32) -> ProcessStart? { ProcessStart(of: pid) }

    func letGo(_ input: HeldInput, in sink: InputSink, tag: Int64) {
        let source = CGEventSource(stateID: .privateState)
        let event: CGEvent?
        switch input {
        case .button(let number):
            let type: CGEventType = switch number {
            case 0: .leftMouseUp
            case 1: .rightMouseUp
            default: .otherMouseUp
            }
            let point: CGPoint? = if case .process(_, _, let at) = sink { at } else { Self.cursor }
            event = CGEvent(
                mouseEventSource: source, mouseType: type, mouseCursorPosition: point ?? .zero, mouseButton: Self.button(number)
            )
        case .key(let code, let flags):
            event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
            event?.flags = CGEventFlags(rawValue: flags)
        }
        if let event { SystemPost.post(event, in: sink, tag: tag) }
    }

    static var cursor: CGPoint? { CGEvent(source: nil)?.location }

    private static func button(_ number: UInt32) -> CGMouseButton { CGMouseButton(rawValue: number) ?? .center }
}

/// The cursor and the buttons that a takeover uses.
protocol PointerHands: Sendable {
    var cursor: CGPoint? { get }
    /// Without an event. Returns whether the cursor is there.
    func returnCursor(to point: CGPoint) -> Bool
    func post(_ event: CGEvent)
    /// Posts the event that lets go, where the cursor is.
    func letGo(_ input: HeldInput)
}

struct SystemPointerHands: PointerHands {
    let tag: Int64

    var cursor: CGPoint? { SystemReleasingHands.cursor }

    func returnCursor(to point: CGPoint) -> Bool {
        guard CGWarpMouseCursorPosition(point) == .success else { return false }
        // Otherwise the system ignores the mouse of the person for a quarter of a second after the jump.
        CGAssociateMouseAndMouseCursorPosition(1)
        return true
    }

    func post(_ event: CGEvent) { SystemPost.post(event, in: .session, tag: tag) }
    func letGo(_ input: HeldInput) { SystemReleasingHands().letGo(input, in: .session, tag: tag) }
}

/// What the plan `verifyOnly` uses: events to one process.
protocol ProcessHands: Sendable {
    func post(_ event: CGEvent, to pid: Int32)
    func letGo(_ input: HeldInput, in sink: InputSink)
}

struct SystemProcessHands: ProcessHands {
    let tag: Int64

    func post(_ event: CGEvent, to pid: Int32) {
        SystemPost.post(event, in: .process(pid: pid, start: ProcessStart(seconds: 0, microseconds: 0), at: .zero), tag: tag)
    }

    func letGo(_ input: HeldInput, in sink: InputSink) { SystemReleasingHands().letGo(input, in: sink, tag: tag) }
}
