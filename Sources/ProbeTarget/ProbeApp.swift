import AppKit

/// Owns the three windows, the event monitor and the driver's command protocol.
///
/// Commands (one JSON object per line, each with an integer "id" echoed in a "reply" line):
///   state                         active, key, main, window order, first responders,
///                                 window numbers, frontmost pid, untagged key count
///   focus      {win}              make that window key and activate the app
///   stall      {ms}               block the main thread for ms (injected stall)
///   set        {stallOnKeyChangeMs?, acceptsFirstMouse?}  stall that long whenever a window becomes key;
///                                 what every canvas answers to acceptsFirstMouse(for:)
///   shutdown   {restorePid?}      if still active, activate restorePid, then quit
/// Every other command is in ProbeCommands.swift.
@MainActor
final class ProbeApp: NSObject, NSApplicationDelegate {
    let recorder: Recorder
    let attachment: Attachment
    let secureEntry: SecureEntry
    private(set) var windows: [ProbeWindow] = []
    var armed: [any DispatchSourceTimer] = []
    /// Windows that `arm` closed. They are gone for good, as the closed window of an ordinary app is.
    private(set) var closed: Set<String> = []
    /// The frames of B and C while they are tabs of one window, otherwise empty.
    var framesBeforeTabs: [String: NSRect] = [:]
    /// A third tab, which no other command knows.
    var extraTab: ProbeWindow?
    private var stallOnKeyChangeMs = 0
    private var acceptsFirstMouse = false
    private var eventMonitor: Any?
    /// The visible frame that the start places come from.
    private var visible = NSRect.zero

    init(recorder: Recorder) {
        self.recorder = recorder
        attachment = Attachment(recorder: recorder)
        secureEntry = SecureEntry(recorder: recorder)
        super.init()
        // With "Prefer tabs: Always" in System Settings, macOS otherwise shows all three as tabs of one window.
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        channel?.onLine = { [weak self] line in self?.handle(line) }
        channel?.onClose = { NSApp.terminate(nil) }

        makeWindows(in: NSScreen.screens.first?.visibleFrame ?? .zero)
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .mouseMoved, .scrollWheel,
        ]
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let isPassedOn = MainActor.assumeIsolated { self?.received(event) != nil }
            return isPassedOn ? event : nil
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(otherAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)

        for window in windows.reversed() { window.window.makeKeyAndOrderFront(nil) }
        _ = windows[0].window.makeFirstResponder(windows[0].textView)
        NSApp.activate()
        var ready: [String: Any] = [
            "pid": Int(getpid()),
            "windowNumbers": Dictionary(uniqueKeysWithValues: windows.map { ($0.name, $0.window.windowNumber) }),
        ]
        if let problem = placeProblem() { ready["problem"] = problem }
        recorder.emit("ready", ready)
    }

    /// Tells the driver about an event before the app gets it. Nil when it is thrown away.
    func received(_ event: NSEvent) -> NSEvent? {
        if secureEntry.throwsAway(event) { return nil }
        recorder.emit("event", recorder.describe(event, at: "app"))
        return event
    }

    /// Why the windows are not where the gates need them, or nil.
    func placeProblem() -> String? {
        layOut()
        if let missing = ProbeLayout.missingRoom(in: visible) { return missing }
        let corners = ProbeLayout.corners(in: visible)
        for target in windows {
            let frame = target.window.frame, corner = corners[target.name] ?? .zero
            if let tabs = target.window.tabbedWindows { return "\(target.name) is one of \(tabs.count) tabs of one window" }
            guard frame.minX == corner.x, frame.maxY == corner.y else {
                return "\(target.name) was to start at \(NSStringFromPoint(corner)) and has the frame "
                    + "\(NSStringFromRect(frame)), counted from the bottom left"
            }
        }
        return nil
    }

    private static let names = ["A", "B", "C"]

    func makeWindows(in visible: NSRect) {
        self.visible = ProbeLayout.wholePoints(visible)
        windows = Self.names.map(makeWindow)
    }

    func makeWindow(_ name: String) -> ProbeWindow {
        let window = ProbeWindow(name: name, topLeft: ProbeLayout.corners(in: visible)[name] ?? .zero, recorder: recorder)
        window.onKeyChange = { [weak self] in self?.stallIfRequested() }
        window.canvas.acceptsFirstMouse = acceptsFirstMouse
        return window
    }

    func close(_ target: ProbeWindow) {
        target.window.close()
        windows.removeAll { $0 === target }
        closed.insert(target.name)
    }

    func reopen(_ name: String) {
        closed.remove(name)
        windows.append(makeWindow(name))
        windows.sort { $0.name < $1.name }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationDidBecomeActive(_ notification: Notification) {
        recorder.emit("active", ["isActive": true, "order": order()])
    }

    func applicationDidResignActive(_ notification: Notification) {
        recorder.emit("active", ["isActive": false, "order": order()])
    }

    func applicationDidHide(_ notification: Notification) { recorder.emit("app", ["change": "hidden"]) }
    func applicationDidUnhide(_ notification: Notification) { recorder.emit("app", ["change": "shown"]) }

    @objc private func otherAppActivated(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard let pid = app?.processIdentifier, pid != getpid() else { return }
        recorder.emit("otherActivation", ["pid": Int(pid)])
    }

    private func order() -> [String] { recorder.order }

    private func stallIfRequested() {
        guard stallOnKeyChangeMs > 0 else { return }
        Thread.sleep(forTimeInterval: Double(stallOnKeyChangeMs) / 1000)
        recorder.emit("stalled", ["ms": stallOnKeyChangeMs, "reason": "keyChange"])
    }

    func state() -> [String: Any] {
        layOut()
        return [
            "active": NSApp.isActive,
            "key": recorder.windowName(NSApp.keyWindow),
            "main": recorder.windowName(NSApp.mainWindow),
            "order": order(),
            "firstResponder": Dictionary(uniqueKeysWithValues: windows.map { ($0.name, $0.firstResponderRole) }),
            "windowNumbers": Dictionary(uniqueKeysWithValues: windows.map { ($0.name, $0.window.windowNumber) }),
            "pid": Int(getpid()),
            "frontmostPid": Int(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1),
            "untaggedKeyEvents": recorder.untaggedKeyEvents,
            "frames": Dictionary(uniqueKeysWithValues: windows.map { ($0.name, Self.json(Self.flip($0.window.frame))) }),
            "visible": windows.filter { $0.window.isVisible && !NSApp.isHidden }.map(\.name),
            "presses": Dictionary(uniqueKeysWithValues: windows.map { ($0.name, $0.presses) }),
            "selection": Dictionary(uniqueKeysWithValues: windows.map { target in
                let range = target.textView.selectedRange()
                return (target.name, [range.location, range.length])
            }),
        ]
    }

    private func handle(_ line: Data) {
        guard let command = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let name = command["cmd"] as? String
        else {
            recorder.emit("reply", ["id": -1, "error": "malformed command"])
            return
        }
        let id = command["id"] as? Int ?? -1
        switch name {
        case "state":
            reply(id, state())
        case "focus":
            guard let target = windows.first(where: { $0.name == command["win"] as? String }) else {
                return reply(id, ["error": "unknown window"])
            }
            target.window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            reply(id, ["ok": true])
        case "stall":
            let ms = command["ms"] as? Int ?? 0
            Thread.sleep(forTimeInterval: Double(ms) / 1000)
            reply(id, ["ok": true, "ms": ms])
        case "set":
            stallOnKeyChangeMs = command["stallOnKeyChangeMs"] as? Int ?? stallOnKeyChangeMs
            acceptsFirstMouse = command["acceptsFirstMouse"] as? Bool ?? acceptsFirstMouse
            windows.forEach { $0.canvas.acceptsFirstMouse = acceptsFirstMouse }
            reply(id, [
                "ok": true, "stallOnKeyChangeMs": stallOnKeyChangeMs, "acceptsFirstMouse": acceptsFirstMouse,
            ])
        case "shutdown":
            var restored = false
            if NSApp.isActive, let pid = command["restorePid"] as? Int,
               let previous = NSRunningApplication(processIdentifier: pid_t(pid))
            {
                restored = previous.activate(from: .current, options: [])
            }
            reply(id, ["ok": true, "restoreRequested": restored])
            NSApp.terminate(nil)
        default:
            reply(id, perform(name, command))
        }
    }

    private func reply(_ id: Int, _ fields: [String: Any]) {
        var line = fields
        line["id"] = id
        recorder.emit("reply", line)
    }
}
