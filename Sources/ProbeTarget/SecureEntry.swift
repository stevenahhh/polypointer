import AppKit

/// A password field that has the focus for at most a second, which turns on secure event input. Every key that comes
/// in that time is thrown away before the field, a window or the log gets it, whoever pressed it: not even that one
/// came is told.
@MainActor
final class SecureEntry {
    static let longest = 1.0
    let field = NSSecureTextField(string: "")
    private let recorder: Recorder
    private var openedAt: Double?
    private var closedAt = -Double.infinity, lastOpened = Double.infinity
    private var timer: (any DispatchSourceTimer)?
    private weak var before: NSResponder?

    init(recorder: Recorder) { self.recorder = recorder }

    func open(in window: NSWindow) -> Bool {
        guard openedAt == nil, window.isKeyWindow, NSApp.isActive, let content = window.contentView else { return false }
        before = window.firstResponder
        startThrowingAway()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.longest)
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.close() } }
        timer.resume()
        self.timer = timer
        field.frame = NSRect(x: 12, y: 2, width: 120, height: 22)
        content.addSubview(field)
        guard window.makeFirstResponder(field), field.currentEditor() != nil else {
            close()
            return false
        }
        recorder.emit("secure", ["on": true])
        return true
    }

    func close() {
        guard openedAt != nil else { return }
        timer?.cancel()
        timer = nil
        if let window = field.window { _ = window.makeFirstResponder(before) }
        field.removeFromSuperview()
        field.stringValue = ""
        stopThrowingAway()
        recorder.emit("secure", ["on": false])
    }

    func startThrowingAway() {
        openedAt = ProcessInfo.processInfo.systemUptime
        lastOpened = openedAt ?? .infinity
    }

    func stopThrowingAway() {
        openedAt = nil
        closedAt = ProcessInfo.processInfo.systemUptime
    }

    /// Also a key that was pressed in that time and is handled only later.
    func throwsAway(_ event: NSEvent) -> Bool {
        guard [.keyDown, .keyUp, .flagsChanged].contains(event.type) else { return false }
        return openedAt != nil || (lastOpened...max(lastOpened, closedAt)).contains(event.timestamp)
    }

    /// For the self-check: keys are made and handed over, not posted, and the windows are never shown.
    static func check() -> Bool {
        var lines = ""
        let recorder = Recorder(channel: nil, tag: 5) { lines += String(decoding: $0, as: UTF8.self) }
        let app = ProbeApp(recorder: recorder)
        app.makeWindows(in: NSRect(x: 0, y: 0, width: 1800, height: 1130))
        func key(_ character: String, code: UInt16, tagged: Bool, at time: Double = ProcessInfo.processInfo.systemUptime) -> NSEvent? {
            guard let made = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: time, windowNumber: 0, context: nil, characters: character,
                charactersIgnoringModifiers: character, isARepeat: false, keyCode: code)?.cgEvent
            else { return nil }
            if tagged { made.setIntegerValueField(.eventSourceUserData, value: 5) }
            return NSEvent(cgEvent: made)
        }
        var isGood = true
        func expect(_ name: String, _ holds: Bool) {
            if !holds { isGood = false }
            print("\(holds ? "ok" : "FAILED"): secure field: \(name)")
        }
        guard let shown = key("q", code: 12, tagged: true) else { return false }
        expect("without it a key of the harness is passed on and told", app.received(shown) != nil && lines.contains("\"keyCode\":12"))
        lines = ""
        let countBefore = recorder.untaggedKeyEvents
        app.secureEntry.startThrowingAway()
        let secret = [("w", 13), ("e", 14), ("r", 15)].flatMap { name, code in [true, false].compactMap { key(name, code: UInt16(code), tagged: $0) } }
        expect("no key gets past it", secret.count == 6 && secret.allSatisfy { app.received($0) == nil })
        let late = key("t", code: 17, tagged: false)
        app.secureEntry.stopThrowingAway()
        expect("nor one that is handled after its end", late.map { app.received($0) == nil } == true)
        expect("no line is written and nothing is counted", lines.isEmpty && recorder.untaggedKeyEvents == countBefore)
        expect("the field and the other texts are empty", app.secureEntry.field.stringValue.isEmpty && app.windows.allSatisfy { $0.textView.string.isEmpty && $0.field.stringValue.isEmpty })
        // The state that the driver can ask for says the same as if no key had come.
        recorder.emit("reply", app.state())
        expect("the state tells no key", !lines.contains("keyCode") && !lines.contains("chars") && lines.contains("\"untaggedKeyEvents\":\(countBefore)"))
        return isGood
    }
}
