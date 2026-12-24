import AppKit
import ApplicationServices

/// Posts tagged mouse events to ProbeTarget, never to a tap, so the cursor of the person stays where it
/// is. Accessibility calls run on their own queue with a short timeout.
@MainActor
final class LiveFocusHands: FocusHands {
    private struct Element: @unchecked Sendable { let ref: AXUIElement }

    private static let queue = DispatchQueue(label: "focus-gate.accessibility", qos: .userInteractive)
    private let pid: pid_t
    private let tag: UInt64
    private let app: Element
    private let windows: [String: Element]
    private let commandButton: Element

    /// Nil when ProbeTarget does not show its windows or the button without a target.
    init?(pid: pid_t, tag: UInt64) async {
        let found = await withCheckedContinuation { continuation in
            Self.queue.async { continuation.resume(returning: Self.find(pid)) }
        }
        guard let found else { return nil }
        self.pid = pid
        self.tag = tag
        (app, windows, commandButton) = found
    }

    var now: Double { ProcessInfo.processInfo.systemUptime }

    func click(_ shape: FocusShape, at spot: FocusSpot) async -> Bool {
        guard let down = event(.leftMouseDown, shape, spot), let up = event(.leftMouseUp, shape, spot) else { return false }
        if shape.movedFirst {
            guard let moved = event(.mouseMoved, shape, spot) else { return false }
            moved.postToPid(pid)
        }
        down.postToPid(pid)
        // The time between down and up is a factor under test.
        if shape.holdMs > 0 { try? await Task.sleep(for: .milliseconds(shape.holdMs)) }
        up.postToPid(pid)
        return true
    }

    /// CoreGraphics keeps no window number in a scroll event, so AppKit goes by the point alone.
    func scroll(at spot: FocusSpot) -> Bool {
        guard let event = CGEvent(
            scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .line, wheelCount: 1, wheel1: -3,
            wheel2: 0, wheel3: 0)
        else { return false }
        event.location = spot.global
        Self.mark(event, spot, tag)
        event.postToPid(pid)
        return true
    }

    func hover(at spot: FocusSpot) -> Bool {
        guard let event = event(.mouseMoved, FocusShape(), spot) else { return false }
        event.postToPid(pid)
        return true
    }

    func ax(_ step: FocusAX) async -> Int32 {
        let app = app, windows = windows, button = commandButton
        return await withCheckedContinuation { continuation in
            Self.queue.async {
                let error: AXError = switch step {
                case .main(let name):
                    windows[name].map { AXUIElementSetAttributeValue($0.ref, kAXMainAttribute as CFString, kCFBooleanTrue) }
                        ?? .invalidUIElement
                case .raise(let name):
                    windows[name].map { AXUIElementPerformAction($0.ref, kAXRaiseAction as CFString) } ?? .invalidUIElement
                case .focusedWindow(let name):
                    windows[name].map { AXUIElementSetAttributeValue(app.ref, kAXFocusedWindowAttribute as CFString, $0.ref) }
                        ?? .invalidUIElement
                case .pressCommandButton:
                    AXUIElementPerformAction(button.ref, kAXPressAction as CFString)
                }
                continuation.resume(returning: error.rawValue)
            }
        }
    }

    private func event(_ type: CGEventType, _ shape: FocusShape, _ spot: FocusSpot) -> CGEvent? {
        Self.event(type, shape, spot, tag: tag)
    }

    static func event(_ type: CGEventType, _ shape: FocusShape, _ spot: FocusSpot, tag: UInt64) -> CGEvent? {
        let clicks = type == .mouseMoved ? 0 : shape.clickState
        let state: CGEventSourceStateID = switch shape.source {
        case .privateState: .privateState
        case .hidSystemState: .hidSystemState
        case .combinedSessionState: .combinedSessionState
        }
        let source = CGEventSource(stateID: state)
        let event: CGEvent?
        if shape.windowBound {
            let kind: NSEvent.EventType = switch type {
            case .leftMouseDown: .leftMouseDown
            case .leftMouseUp: .leftMouseUp
            default: .mouseMoved
            }
            event = NSEvent.mouseEvent(
                with: kind, location: spot.local, modifierFlags: [], timestamp: 0, windowNumber: spot.window,
                context: nil, eventNumber: 0, clickCount: clicks, pressure: type == .leftMouseDown ? 1 : 0)?.cgEvent
            // NSEvent chooses a source and a time of its own, which would be two more factors.
            event?.setSource(source)
            event?.timestamp = 0
            event?.location = spot.global
        } else {
            event = CGEvent(
                mouseEventSource: source, mouseType: type, mouseCursorPosition: spot.global,
                mouseButton: .left)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        }
        // The session source brings the modifier keys the person holds, which would be a second factor.
        event?.flags = []
        if shape.timestamped { event?.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
        if let event { mark(event, spot, tag) }
        return event
    }

    private static func mark(_ event: CGEvent, _ spot: FocusSpot, _ tag: UInt64) {
        event.setIntegerValueField(.eventSourceUserData, value: Int64(bitPattern: tag))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(spot.window))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(spot.window))
    }

    private nonisolated static func find(_ pid: pid_t) -> (Element, [String: Element], Element)? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var windows: [String: Element] = [:]
        for window in elements(app, kAXWindowsAttribute) {
            AXUIElementSetMessagingTimeout(window, 0.25)
            if let title = string(window, kAXTitleAttribute) { windows[title] = Element(ref: window) }
        }
        guard windows["A"] != nil, let b = windows["B"],
              let button = elements(b.ref, kAXChildrenAttribute).first(where: {
                  string($0, kAXRoleAttribute) == kAXButtonRole && string($0, kAXTitleAttribute) == "Command"
              })
        else { return nil }
        AXUIElementSetMessagingTimeout(button, 0.25)
        return (Element(ref: app), windows, Element(ref: button))
    }

    private nonisolated static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private nonisolated static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
}
