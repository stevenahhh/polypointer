import AppKit

final class RecordingWindow: NSWindow {
    var onFirstResponderChange: ((NSResponder?) -> Void)?

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let changed = super.makeFirstResponder(responder)
        if changed { onFirstResponderChange?(firstResponder) }
        return changed
    }
}

final class Canvas: NSView {
    var onEvent: ((NSEvent) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondarySystemFill.setFill()
        dirtyRect.fill()
    }

    override func mouseDown(with event: NSEvent) {
        onEvent?(event)
        window?.makeFirstResponder(self)
    }
    override func mouseUp(with event: NSEvent) { onEvent?(event) }
    override func mouseDragged(with event: NSEvent) { onEvent?(event) }
    override func mouseMoved(with event: NSEvent) { onEvent?(event) }
    override func rightMouseDown(with event: NSEvent) { onEvent?(event) }
    override func rightMouseUp(with event: NSEvent) { onEvent?(event) }
    override func otherMouseDown(with event: NSEvent) { onEvent?(event) }
    override func otherMouseUp(with event: NSEvent) { onEvent?(event) }
    override func scrollWheel(with event: NSEvent) { onEvent?(event) }
    override func keyDown(with event: NSEvent) { onEvent?(event) }
    override func keyUp(with event: NSEvent) { onEvent?(event) }
}

@MainActor
final class ProbeWindow: NSObject, NSWindowDelegate {
    let name: String
    let window: RecordingWindow
    let textView: NSTextView
    let field = NSTextField(string: "")
    let button = NSButton(title: "Press", target: nil, action: nil)
    let slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    let canvas = Canvas()
    private let recorder: Recorder
    var onKeyChange: (() -> Void)?

    init(name: String, origin: NSPoint, recorder: Recorder) {
        self.name = name
        self.recorder = recorder
        window = RecordingWindow(
            contentRect: NSRect(origin: origin, size: NSSize(width: 420, height: 320)),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        let scroll = NSTextView.scrollableTextView()
        textView = scroll.documentView as! NSTextView
        super.init()

        window.identifier = NSUserInterfaceItemIdentifier(name)
        window.title = name
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.onFirstResponderChange = { [weak self] responder in
            guard let self else { return }
            self.recorder.emit("firstResponder", ["win": self.name, "role": self.role(of: responder)])
        }
        button.target = self
        button.action = #selector(pressed)
        slider.target = self
        slider.action = #selector(slid)
        canvas.onEvent = { [weak self] event in
            guard let self else { return }
            self.recorder.emit("event", self.recorder.describe(event, at: "canvas"))
        }

        let stack = NSStackView(views: [scroll, field, button, slider, canvas])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        for view in [scroll, field, slider, canvas] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }
        scroll.heightAnchor.constraint(equalToConstant: 90).isActive = true
        canvas.heightAnchor.constraint(equalToConstant: 90).isActive = true
        window.contentView = stack
    }

    func role(of responder: NSResponder?) -> String {
        guard let responder else { return "none" }
        if responder === textView { return "textView" }
        if let editor = responder as? NSTextView, editor.delegate === field { return "textField" }
        if responder === field { return "textField" }
        if responder === canvas { return "canvas" }
        if responder === button { return "button" }
        if responder === slider { return "slider" }
        if responder === window { return "window" }
        return "other"
    }

    var firstResponderRole: String { role(of: window.firstResponder) }

    @objc private func pressed() {
        recorder.emit("action", ["win": name, "control": "button"])
    }

    @objc private func slid() {
        recorder.emit("action", ["win": name, "control": "slider", "value": slider.doubleValue])
    }

    func windowDidBecomeKey(_ notification: Notification) {
        recorder.emit("key", ["win": name, "isKey": true])
        onKeyChange?()
    }

    func windowDidResignKey(_ notification: Notification) {
        recorder.emit("key", ["win": name, "isKey": false])
    }

    func windowDidBecomeMain(_ notification: Notification) {
        recorder.emit("main", ["win": name, "isMain": true])
    }

    func windowDidResignMain(_ notification: Notification) {
        recorder.emit("main", ["win": name, "isMain": false])
    }
}
