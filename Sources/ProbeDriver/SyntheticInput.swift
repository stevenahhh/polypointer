import CoreGraphics

/// Posts tagged events to one process from a private event source, so ProbeTarget logs
/// their identity and HumanSentinel ignores them.
@MainActor
struct SyntheticInput {
    let tag: UInt64
    private let source = CGEventSource(stateID: .privateState)

    init(tag: UInt64) {
        self.tag = tag
    }

    func key(_ code: CGKeyCode, to pid: pid_t) -> Bool {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
                return false
            }
            event.setIntegerValueField(.eventSourceUserData, value: Int64(bitPattern: tag))
            event.postToPid(pid)
        }
        return true
    }

    /// Posts one tagged mouse-moved event at the current cursor position through the session
    /// tap, which moves nothing but lets HumanSentinel prove that its tap is live.
    func sessionTapProbe() -> Bool {
        guard let location = CGEvent(source: nil)?.location,
              let event = CGEvent(
                mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: location,
                mouseButton: .left)
        else { return false }
        event.setIntegerValueField(.eventSourceUserData, value: Int64(bitPattern: tag))
        event.post(tap: .cgSessionEventTap)
        return true
    }

    /// ANSI letter keys a to z, for trials that need distinct keys.
    static let letterKeys: [CGKeyCode] = [
        0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E,
        0x2D, 0x1F, 0x23, 0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06,
    ]
}
