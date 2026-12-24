import CoreGraphics
import SystemKit

/// Lets go of input through the system. Whatever Polypointer posts must come from a private source and enter
/// at the session tap: the state of the hardware then stays the person's alone, which `personHolds` relies on.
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
        event?.setIntegerValueField(.eventSourceUserData, value: tag)
        switch sink {
        case .session: event?.post(tap: .cgSessionEventTap)
        case .process(let pid, _, _): event?.postToPid(pid)
        }
    }

    static var cursor: CGPoint? { CGEvent(source: nil)?.location }

    private static func button(_ number: UInt32) -> CGMouseButton { CGMouseButton(rawValue: number) ?? .center }
}
