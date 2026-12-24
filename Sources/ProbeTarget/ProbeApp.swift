import AppKit

/// Owns the three windows, the event monitor and the driver's command protocol.
///
/// Commands (one JSON object per line, each with an integer "id" echoed in a "reply" line):
///   state                         active, key, main, window order, first responders,
///                                 window numbers, frontmost pid, untagged key count
///   focus      {win}              make that window key and activate the app
///   stall      {ms}               block the main thread for ms (injected stall)
///   set        {stallOnKeyChangeMs}  stall that long whenever a window becomes key
///   shutdown   {restorePid?}      if still active, activate restorePid, then quit
/// Every other command is in ProbeCommands.swift.
@MainActor
final class ProbeApp: NSObject, NSApplicationDelegate {
    let recorder: Recorder
    let attachment: Attachment
    private(set) var windows: [ProbeWindow] = []
    var armed: [any DispatchSourceTimer] = []
    private var stallOnKeyChangeMs = 0
    private var eventMonitor: Any?

    init(recorder: Recorder) {
        self.recorder = recorder
        attachment = Attachment(recorder: recorder)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        channel?.onLine = { [weak self] line in self?.handle(line) }
        channel?.onClose = { NSApp.terminate(nil) }

        windows = ["A", "B", "C"].enumerated().map { index, name in
            let offset = CGFloat(index) * 60
            let window = ProbeWindow(
                name: name, origin: NSPoint(x: 160 + offset, y: 220 + offset), recorder: recorder)
            window.onKeyChange = { [weak self] in self?.stallIfRequested() }
            return window
        }
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .mouseMoved, .scrollWheel,
        ]
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recorder.emit("event", self.recorder.describe(event, at: "app"))
            }
            return event
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(otherAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)

        for window in windows.reversed() { window.window.makeKeyAndOrderFront(nil) }
        _ = windows[0].window.makeFirstResponder(windows[0].textView)
        NSApp.activate()
        recorder.emit("ready", [
            "pid": Int(getpid()),
            "windowNumbers": Dictionary(uniqueKeysWithValues: windows.map { ($0.name, $0.window.windowNumber) }),
        ])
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

    private func order() -> [String] {
        NSApp.orderedWindows.compactMap { $0.identifier?.rawValue }
    }

    private func stallIfRequested() {
        guard stallOnKeyChangeMs > 0 else { return }
        Thread.sleep(forTimeInterval: Double(stallOnKeyChangeMs) / 1000)
        recorder.emit("stalled", ["ms": stallOnKeyChangeMs, "reason": "keyChange"])
    }

    private func state() -> [String: Any] {
        [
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
            reply(id, ["ok": true, "stallOnKeyChangeMs": stallOnKeyChangeMs])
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
