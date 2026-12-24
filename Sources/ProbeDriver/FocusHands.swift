import AppKit
import ApplicationServices

/// Posts tagged mouse events to ProbeTarget, never to a tap, so the cursor of the person stays where it
/// is. Accessibility calls run on their own queue with a short timeout.
@MainActor
final class LiveFocusHands: FocusHands {
    private struct Element: @unchecked Sendable { let ref: AXUIElement }

    private struct Found: Sendable {
        let app: Element
        let windows: [String: Element]
        let commandButton: Element
    }

    private static let queue = DispatchQueue(label: "focus-gate.accessibility", qos: .userInteractive)
    private let pid: pid_t
    private let tag: UInt64
    private let app: Element
    private let windows: [String: Element]
    private let commandButton: Element

    private init(pid: pid_t, tag: UInt64, _ found: Found) {
        self.pid = pid
        self.tag = tag
        (app, windows, commandButton) = (found.app, found.windows, found.commandButton)
    }

    /// Finds the windows and the button without a target. A new app may not show them to accessibility yet,
    /// so this looks again whenever accessibility reports a change, for `limit` seconds.
    static func find(pid: pid_t, tag: UInt64, limit: Double = 3) async -> (hands: Result<LiveFocusHands, FocusMissing>, detail: [String: Any]) {
        let began = ProcessInfo.processInfo.systemUptime
        let changes = AccessibilityChanges(limit: limit)
        let watching = await onQueue { changes.watch(pid) }
        let search = await FocusSearch(changes.stream) { await onQueue { look(pid) } }
        changes.stop()
        return (search.result.map { LiveFocusHands(pid: pid, tag: tag, $0) }, [
            "looks": search.looks, "firstLookLacked": search.first?.description ?? "nothing", "watchError": Int(watching),
            "ms": ((ProcessInfo.processInfo.systemUptime - began) * 1000).rounded(),
        ])
    }

    private static func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: work()) } }
    }

    var now: Double { ProcessInfo.processInfo.systemUptime }

    func click(_ shape: FocusShape, at spot: FocusSpot) async -> Bool {
        guard let down = event(shape.rightButton ? .rightMouseDown : .leftMouseDown, shape, spot),
              let up = event(shape.rightButton ? .rightMouseUp : .leftMouseUp, shape, spot)
        else { return false }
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

    func scroll(at spot: FocusSpot, namesWindow: Bool) -> Bool {
        guard let event = Self.scroll(spot, namesWindow: namesWindow, tag: tag) else { return false }
        event.postToPid(pid)
        return true
    }

    /// CGEvent has no public field for the window of a scroll and NSEvent makes no scroll. A mouse event of
    /// NSEvent that names the window keeps it when it is turned into a scroll. The fields for the window under
    /// the pointer stay out: in a scroll event they mean something else and move its point.
    static func scroll(_ spot: FocusSpot, namesWindow: Bool, tag: UInt64) -> CGEvent? {
        let lines = -3.0, event: CGEvent?
        if namesWindow {
            event = Self.event(.mouseMoved, FocusShape(), spot, tag: tag, marksWindow: false)
            event?.type = .scrollWheel
            event?.setDoubleValueField(.scrollWheelEventDeltaAxis1, value: lines)
            event?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: lines)
            event?.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: lines * 10)
        } else {
            event = CGEvent(
                scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .line, wheelCount: 1, wheel1: Int32(lines),
                wheel2: 0, wheel3: 0)
            event?.location = spot.global
            event?.setIntegerValueField(.eventSourceUserData, value: Int64(bitPattern: tag))
        }
        return event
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
                case .pressCheckBox:
                    windows["B"].flatMap { Self.elements($0.ref, kAXChildrenAttribute).found.first { Self.string($0, kAXRoleAttribute) == kAXCheckBoxRole } }
                        .map { AXUIElementPerformAction($0, kAXPressAction as CFString) } ?? .invalidUIElement
                case .pressToolbarItem:
                    windows["B"].flatMap { Self.toolbarItem(of: $0.ref) }
                        .map { AXUIElementPerformAction($0, kAXPressAction as CFString) } ?? .invalidUIElement
                }
                continuation.resume(returning: error.rawValue)
            }
        }
    }

    func mainWindow() async -> String? {
        let app = app
        return await Self.onQueue {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app.ref, kAXMainWindowAttribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID()
            else { return nil }
            let window = value as! AXUIElement
            AXUIElementSetMessagingTimeout(window, 0.25)
            return Self.string(window, kAXTitleAttribute)
        }
    }

    private nonisolated static func toolbarItem(of window: AXUIElement) -> AXUIElement? {
        elements(window, kAXChildrenAttribute).found.first { string($0, kAXRoleAttribute) == kAXToolbarRole }
            .flatMap { elements($0, kAXChildrenAttribute).found.first { string($0, kAXRoleAttribute) == kAXButtonRole } }
    }

    private func event(_ type: CGEventType, _ shape: FocusShape, _ spot: FocusSpot) -> CGEvent? {
        Self.event(type, shape, spot, tag: tag)
    }

    static func event(_ type: CGEventType, _ shape: FocusShape, _ spot: FocusSpot, tag: UInt64, marksWindow: Bool = true) -> CGEvent? {
        let clicks = type == .mouseMoved ? 0 : shape.clickState
        let state: CGEventSourceStateID = switch shape.source {
        case .privateState: .privateState
        case .hidSystemState: .hidSystemState
        case .combinedSessionState: .combinedSessionState
        }
        let source = CGEventSource(stateID: state)
        let event: CGEvent?
        if shape.address == .window {
            let kind: NSEvent.EventType = switch type {
            case .leftMouseDown: .leftMouseDown
            case .leftMouseUp: .leftMouseUp
            case .rightMouseDown: .rightMouseDown
            case .rightMouseUp: .rightMouseUp
            default: .mouseMoved
            }
            // For a window of another app NSEvent only turns the point over, by the height of the main display.
            let turned = CGPoint(x: spot.fromTop.x, y: CGDisplayBounds(CGMainDisplayID()).height - spot.fromTop.y)
            event = NSEvent.mouseEvent(
                with: kind, location: turned, modifierFlags: [], timestamp: 0, windowNumber: spot.window,
                context: nil, eventNumber: 0, clickCount: clicks, pressure: [.leftMouseDown, .rightMouseDown].contains(type) ? 1 : 0)?.cgEvent
            // NSEvent chooses a source and a time of its own, which would be two more factors.
            event?.setSource(source)
            event?.timestamp = 0
            // Setting the location would erase the point in the window, so a wrong one is not posted.
            guard let place = event?.location, abs(place.x - spot.fromTop.x) <= 1, abs(place.y - spot.fromTop.y) <= 1
            else { return nil }
        } else {
            event = CGEvent(
                mouseEventSource: source, mouseType: type,
                mouseCursorPosition: shape.address == .globalPoint ? spot.global : spot.fromTop, mouseButton: shape.rightButton ? .right : .left)
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        }
        // The session source brings the modifier keys the person holds, which would be a second factor.
        event?.flags = shape.command ? .maskCommand : []
        if shape.timestamped { event?.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
        event?.setIntegerValueField(.eventSourceUserData, value: Int64(bitPattern: tag))
        if let event, marksWindow { mark(event, spot) }
        return event
    }

    private static func mark(_ event: CGEvent, _ spot: FocusSpot) {
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(spot.window))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(spot.window))
    }

    private nonisolated static func look(_ pid: pid_t) -> Result<Found, FocusMissing> {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var windows: [String: Element] = [:]
        let shown = elements(app, kAXWindowsAttribute)
        for window in shown.found {
            AXUIElementSetMessagingTimeout(window, 0.25)
            if let title = string(window, kAXTitleAttribute) { windows[title] = Element(ref: window) }
        }
        guard windows["A"] != nil, let b = windows["B"] else {
            return .failure(FocusMissing(
                "accessibility: windows A and B are needed, it shows \(shown.found.count) with the titles "
                    + "\(windows.keys.sorted()) (error \(shown.error))"))
        }
        let content = elements(b.ref, kAXChildrenAttribute)
        let seen = content.found.map { (string($0, kAXRoleAttribute) ?? "no role", string($0, kAXTitleAttribute) ?? "") }
        guard let index = seen.firstIndex(where: { $0 == (kAXButtonRole, "Command") }) else {
            return .failure(FocusMissing(
                "accessibility: window B needs a button Command, it shows "
                    + "\(seen.map { "\($0.0) \($0.1)" }) (error \(content.error))"))
        }
        let button = content.found[index]
        AXUIElementSetMessagingTimeout(button, 0.25)
        return .success(Found(app: Element(ref: app), windows: windows, commandButton: Element(ref: button)))
    }

    private nonisolated static func elements(
        _ element: AXUIElement, _ attribute: String
    ) -> (found: [AXUIElement], error: Int32) {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (value as? [AXUIElement] ?? [], error.rawValue)
    }

    private nonisolated static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
}

/// Says when accessibility reports that windows or content of an app appeared. The stream ends at the limit.
private final class AccessibilityChanges: @unchecked Sendable {
    let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private var observer: AXObserver?

    init(limit: Double) {
        (stream, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [continuation] in continuation.finish() }
    }

    /// The last error, 0 for none. Blocks for as long as the app takes to answer. Call `stop` afterwards.
    func watch(_ pid: pid_t) -> Int32 {
        let created = AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            Unmanaged<AccessibilityChanges>.fromOpaque(context).takeUnretainedValue().continuation.yield()
        }, &observer)
        guard created == .success, let observer else { return created.rawValue }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        let app = AXUIElementCreateApplication(pid), context = Unmanaged.passUnretained(self).toOpaque()
        AXUIElementSetMessagingTimeout(app, 0.25)
        var last = AXError.success
        for name in [
            kAXWindowCreatedNotification, kAXCreatedNotification, kAXFocusedWindowChangedNotification,
            kAXMainWindowChangedNotification, kAXApplicationActivatedNotification, kAXLayoutChangedNotification,
        ] {
            let error = AXObserverAddNotification(observer, app, name as CFString, context)
            if error != .success { last = error }
        }
        return last.rawValue
    }

    /// Callbacks run on the main thread, so none comes after this.
    @MainActor
    func stop() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
        continuation.finish()
    }
}
