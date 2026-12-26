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

}
