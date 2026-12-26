import ApplicationServices
import Foundation

/// A window as accessibility describes it. `element` is for calls on the lane of its process.
public struct AXWindow: Hashable, Sendable {
    public let element: AXElement
    public let title: String?
    /// In global points, origin at the top left of the main display.
    public let frame: CGRect

    public init(element: AXElement, title: String?, frame: CGRect) {
        self.element = element
        self.title = title
        self.frame = frame
    }
}

/// An immutable accessibility reference. Core Foundation retains and compares it from any thread;
/// every call that uses it goes to another process and belongs on that process's lane.
public struct AXElement: Hashable, @unchecked Sendable {
    public let raw: AXUIElement

    public init(_ raw: AXUIElement) { self.raw = raw }
}

struct AXFailure: Error, Hashable {
    let code: Int32

    /// Not a code of the system.
    static let ownProcess = AXFailure(code: .min)

    static func check(_ error: AXError) throws(AXFailure) {
        guard error == .success else { throw AXFailure(code: error.rawValue) }
    }
}

/// A live subscription; it ends when released.
protocol AXObservation: AnyObject, Sendable {}

/// Blocking calls into another process. Run them only on that process's lane.
protocol AccessibilitySystem: Sendable {
    func windows(pid: Int32) throws -> [AXWindow]
    /// Nil when the app answers that it has none.
    func focusedWindow(pid: Int32) throws -> AXWindow?
    /// What `element` is now. Throws when it no longer answers or is not a window of `pid`. An element taken while its
    /// window was on screen goes on answering when another Space is shown, though `windows` then does not name it.
    func window(of element: AXElement, pid: Int32) throws -> AXWindow
    /// Whether the window is minimized or its app hidden, as far as the app says.
    func isPutAway(_ window: AXWindow, pid: Int32) -> Bool
    /// Every tab bar right inside the window.
    func tabBars(of window: AXWindow) throws -> [[AXTab]]
    func observeFocus(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation
    /// Reports that a window of the app appeared, moved, or changed its size or title.
    func observeLayout(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation
    func observeClose(of window: AXWindow, pid: Int32, _ onClose: @escaping @Sendable () -> Void) throws -> any AXObservation
    func observeResize(of window: AXWindow, pid: Int32, _ onResize: @escaping @Sendable () -> Void) throws -> any AXObservation
}

/// It never asks the own process. AppKit answers such a call on the thread of the caller, not on the main
/// thread, and a window with accessibility code of its own then crashes. Going to the main thread instead
/// could deadlock, and nobody needs the answer: windows of this app are never leased, and while it is in
/// front the focus is unknown in its windows only.
final class LiveAccessibility: AccessibilitySystem {
    /// Below the callers' lane deadlines, so a stalled app normally returns an error and frees its
    /// lane instead of hanging it.
    private static let messagingTimeout: Float = 0.5
    private let thread = ObserverThread()

    func windows(pid: Int32) throws -> [AXWindow] {
        guard let elements = try copy(kAXWindowsAttribute, of: application(pid)) as? [AXUIElement] else {
            throw AXFailure(code: AXError.illegalArgument.rawValue)
        }
        return try elements.map(describe)
    }

    func window(of element: AXElement, pid: Int32) throws -> AXWindow {
        var owner: pid_t = 0
        try AXFailure.check(AXUIElementGetPid(element.raw, &owner))
        guard owner == pid, try copy(kAXRoleAttribute, of: element.raw) as? String == kAXWindowRole else {
            throw AXFailure(code: AXError.invalidUIElement.rawValue)
        }
        return try describe(element.raw)
    }

    func focusedWindow(pid: Int32) throws -> AXWindow? {
        let value: CFTypeRef
        do {
            value = try copy(kAXFocusedWindowAttribute, of: application(pid))
        } catch let failure as AXFailure where failure.code == AXError.noValue.rawValue {
            return nil
        }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw AXFailure(code: AXError.illegalArgument.rawValue)
        }
        return try describe(value as! AXUIElement)
    }

    func isPutAway(_ window: AXWindow, pid: Int32) -> Bool {
        [(window.element.raw, kAXMinimizedAttribute), (application(pid), kAXHiddenAttribute)].contains { element, name in
            (try? copy(name, of: element)) as? Bool == true
        }
    }

    func tabBars(of window: AXWindow) throws -> [[AXTab]] {
        let children: [AXUIElement]
        do {
            children = try elements(kAXChildrenAttribute, of: window.element.raw)
        } catch let failure as AXFailure
            where [AXError.noValue, .attributeUnsupported].map(\.rawValue).contains(failure.code) {
            return []
        }
        return try children.filter { role(of: $0) == kAXTabGroupRole }.map { bar in
            let tabs = try (try? elements(kAXTabsAttribute, of: bar)) ?? elements(kAXChildrenAttribute, of: bar)
            return tabs.filter { role(of: $0) == kAXRadioButtonRole }.map { tab in
                AXTab(
                    title: (try? copy(kAXTitleAttribute, of: tab)) as? String,
                    isSelected: ((try? copy(kAXValueAttribute, of: tab)) as? NSNumber)?.boolValue == true)
            }
        }
    }

    private func elements(_ attribute: String, of element: AXUIElement) throws -> [AXUIElement] {
        guard let found = try copy(attribute, of: element) as? [AXUIElement] else {
            throw AXFailure(code: AXError.illegalArgument.rawValue)
        }
        for element in found { AXUIElementSetMessagingTimeout(element, Self.messagingTimeout) }
        return found
    }

    private func role(of element: AXUIElement) -> String? { (try? copy(kAXRoleAttribute, of: element)) as? String }

    func observeFocus(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation {
        try LiveObservation(
            pid: pid, element: application(pid),
            notifications: [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification],
            thread: thread, handler: onChange
        )
    }

    func observeClose(of window: AXWindow, pid: Int32, _ onClose: @escaping @Sendable () -> Void) throws -> any AXObservation {
        try LiveObservation(
            pid: pid, element: window.element.raw, notifications: [kAXUIElementDestroyedNotification],
            thread: thread, handler: onClose
        )
    }

    func observeResize(of window: AXWindow, pid: Int32, _ onResize: @escaping @Sendable () -> Void) throws -> any AXObservation {
        try LiveObservation(
            pid: pid, element: window.element.raw, notifications: [kAXWindowResizedNotification],
            thread: thread, handler: onResize
        )
    }

    /// An app without one of these notifications is still followed, only checked less often.
    func observeLayout(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation {
        try LiveObservation(
            pid: pid, element: application(pid),
            notifications: [
                kAXWindowMovedNotification, kAXWindowResizedNotification, kAXTitleChangedNotification,
                kAXWindowCreatedNotification, kAXWindowDeminiaturizedNotification,
            ],
            allowsUnsupported: true, thread: thread, handler: onChange
        )
    }

    private func application(_ pid: Int32) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
        return element
    }

    private func describe(_ element: AXUIElement) throws -> AXWindow {
        AXUIElementSetMessagingTimeout(element, Self.messagingTimeout)
        var origin = CGPoint.zero
        var size = CGSize.zero
        try read(kAXPositionAttribute, of: element, as: .cgPoint, into: &origin)
        try read(kAXSizeAttribute, of: element, as: .cgSize, into: &size)
        // A window without a title is normal; matching treats it as unknown.
        let title = (try? copy(kAXTitleAttribute, of: element)) as? String
        return AXWindow(element: AXElement(element), title: title, frame: CGRect(origin: origin, size: size))
    }

    /// Every read goes through here.
    private func copy(_ attribute: String, of element: AXUIElement) throws -> CFTypeRef {
        var pid: pid_t = 0
        try AXFailure.check(AXUIElementGetPid(element, &pid))
        guard pid != getpid() else { throw AXFailure.ownProcess }
        var value: CFTypeRef?
        try AXFailure.check(AXUIElementCopyAttributeValue(element, attribute as CFString, &value))
        guard let value else { throw AXFailure(code: AXError.noValue.rawValue) }
        return value
    }

    private func read<T: BitwiseCopyable>(_ attribute: String, of element: AXUIElement, as type: AXValueType, into result: inout T) throws {
        let value = try copy(attribute, of: element)
        guard CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, type, &result) else {
            throw AXFailure(code: AXError.illegalArgument.rawValue)
        }
    }
}

/// The run loop that receives accessibility notifications, apart from the main thread so that a
/// busy interface does not delay them. It sleeps while there are none.
private final class ObserverThread: @unchecked Sendable {
    private final class Box: @unchecked Sendable { var runLoop: CFRunLoop? }

    let runLoop: CFRunLoop

    init() {
        let box = Box()
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            // A run loop without a source returns at once; this one never fires.
            var context = CFRunLoopSourceContext()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFRunLoopSourceCreate(nil, 0, &context), .commonModes)
            box.runLoop = CFRunLoopGetCurrent()
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "polypointer.ax-observers"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        runLoop = box.runLoop!
    }

    deinit { CFRunLoopStop(runLoop) }
}

private final class LiveObservation: AXObservation, @unchecked Sendable {
    private final class Handler: Sendable {
        let run: @Sendable () -> Void

        init(_ run: @escaping @Sendable () -> Void) { self.run = run }
    }

    private final class Subscription: @unchecked Sendable {
        let observer: AXObserver
        let handler: Handler

        init(observer: AXObserver, handler: Handler) {
            self.observer = observer
            self.handler = handler
        }
    }

    private let subscription: Subscription
    private let thread: ObserverThread

    init(
        pid: Int32, element: AXUIElement, notifications: [String], allowsUnsupported: Bool = false, thread: ObserverThread,
        handler: @escaping @Sendable () -> Void
    ) throws {
        guard pid != getpid() else { throw AXFailure.ownProcess }
        var created: AXObserver?
        try AXFailure.check(AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            Unmanaged<Handler>.fromOpaque(context).takeUnretainedValue().run()
        }, &created))
        guard let created else { throw AXFailure(code: AXError.failure.rawValue) }
        subscription = Subscription(observer: created, handler: Handler(handler))
        self.thread = thread
        CFRunLoopAddSource(thread.runLoop, AXObserverGetRunLoopSource(created), .commonModes)
        let context = Unmanaged.passUnretained(subscription.handler).toOpaque()
        for name in notifications {
            let error = AXObserverAddNotification(created, element, name as CFString, context)
            if allowsUnsupported, error == .notificationUnsupported { continue }
            try AXFailure.check(error)
        }
    }

    /// The source is removed on the thread that runs callbacks, and the handler lives until then,
    /// so no callback can see a released handler.
    deinit {
        let last = subscription
        CFRunLoopPerformBlock(thread.runLoop, CFRunLoopMode.commonModes.rawValue) {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(last.observer), .commonModes)
        }
        CFRunLoopWakeUp(thread.runLoop)
    }
}
