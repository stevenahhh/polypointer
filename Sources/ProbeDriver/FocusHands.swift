import AppKit
import ApplicationServices

/// Reads and sets the main window of ProbeTarget through accessibility, on a queue of its own with a short timeout.
@MainActor
final class LiveFocusHands {
    private struct Element: @unchecked Sendable { let ref: AXUIElement }

    private struct Found: Sendable {
        let app: Element
        let windows: [String: Element]
    }

    private static let queue = DispatchQueue(label: "ax-live.accessibility", qos: .userInteractive)
    private let app: Element
    private let windows: [String: Element]

    private init(_ found: Found) {
        (app, windows) = (found.app, found.windows)
    }

    /// Finds the windows without a target. A new app may not show them to accessibility yet,
    /// so this looks again whenever accessibility reports a change, for `limit` seconds.
    static func find(pid: pid_t, limit: Double = 3) async -> (hands: Result<LiveFocusHands, FocusMissing>, detail: [String: Any]) {
        let began = ProcessInfo.processInfo.systemUptime
        let changes = AccessibilityChanges(limit: limit)
        let watching = await onQueue { changes.watch(pid) }
        let search = await FocusSearch(changes.stream) { await onQueue { look(pid) } }
        changes.stop()
        return (search.result.map { LiveFocusHands($0) }, [
            "looks": search.looks, "firstLookLacked": search.first?.description ?? "nothing", "watchError": Int(watching),
            "ms": ((ProcessInfo.processInfo.systemUptime - began) * 1000).rounded(),
        ])
    }

    private static func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: work()) } }
    }

    /// The AXError code, 0 for success. It never blocks the main thread.
    func makeMain(_ name: String) async -> Int32 {
        let window = windows[name]
        return await Self.onQueue {
            window.map { AXUIElementSetAttributeValue($0.ref, kAXMainAttribute as CFString, kCFBooleanTrue) }?.rawValue
                ?? AXError.invalidUIElement.rawValue
        }
    }

    /// The title of the main window as accessibility tells it, also while the app is not active.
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

    private nonisolated static func look(_ pid: pid_t) -> Result<Found, FocusMissing> {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var windows: [String: Element] = [:]
        let shown = elements(app, kAXWindowsAttribute)
        for window in shown.found {
            AXUIElementSetMessagingTimeout(window, 0.25)
            if let title = string(window, kAXTitleAttribute) { windows[title] = Element(ref: window) }
        }
        guard windows["A"] != nil, windows["B"] != nil else {
            return .failure(FocusMissing(
                "accessibility: windows A and B are needed, it shows \(shown.found.count) with the titles "
                    + "\(windows.keys.sorted()) (error \(shown.error))"))
        }
        return .success(Found(app: Element(ref: app), windows: windows))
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
