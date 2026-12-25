import AppKit

final class RecordingWindow: NSWindow {
    var onFirstResponderChange: ((NSResponder?) -> Void)?
    var onCommand: (() -> Void)?

    /// The action of the button "Command", which has no target. AppKit sends it to the key window first.
    @objc func probeCommand(_ sender: Any?) { onCommand?() }

    /// Set by `--self-check`: no command can bring a window on the screen then.
    static var isNeverShown = false

    override func order(_ place: NSWindow.OrderingMode, relativeTo otherWindow: Int) {
        if !Self.isNeverShown { super.order(place, relativeTo: otherWindow) }
    }

    override func orderFront(_ sender: Any?) {
        if !Self.isNeverShown { super.orderFront(sender) }
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        if !Self.isNeverShown { super.makeKeyAndOrderFront(sender) }
    }

    /// AppKit otherwise keeps the title bar on the screen.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let changed = super.makeFirstResponder(responder)
        if changed { onFirstResponderChange?(firstResponder) }
        return changed
    }
}

final class Canvas: NSView {
    var onEvent: ((NSEvent) -> Void)?
    var acceptsFirstMouse = false
    /// While set, accessibility sees the canvas, as a text that counts the clicks whose release arrived.
    var countsClicks = false {
        didSet {
            setAccessibilityElement(countsClicks)
            setAccessibilityRole(countsClicks ? .staticText : nil)
            setAccessibilityLabel(countsClicks ? "Canvas" : nil)
            clicks = 0
        }
    }
    private var clicks = 0 {
        didSet {
            setAccessibilityValue(countsClicks ? "Clicks: \(clicks)" : nil)
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { acceptsFirstMouse }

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
    override func mouseUp(with event: NSEvent) {
        onEvent?(event)
        if countsClicks { clicks += 1 }
    }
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
final class ProbeWindow: NSObject, NSWindowDelegate, NSTextViewDelegate, NSTextFieldDelegate, NSTableViewDataSource,
    NSTableViewDelegate, NSToolbarDelegate
{
    let name: String
    let window: RecordingWindow
    let textView: NSTextView
    let field = NSTextField(string: "")
    private(set) var button = NSButton(title: "Press", target: nil, action: nil)
    /// Lets a press be seen through accessibility.
    private let pressCount = NSTextField(labelWithString: "Presses: 0")
    private(set) var presses = 0
    private(set) var popUp: NSPopUpButton?
    private static let toolbarCommand = NSToolbarItem.Identifier("ToolbarCommand")
    private var secure: NSSecureTextField?
    private var extras: [NSView] = []
    private let command = NSButton(title: "Command", target: nil, action: #selector(RecordingWindow.probeCommand))
    private let checkBox = NSButton(checkboxWithTitle: "Command Box", target: nil, action: #selector(RecordingWindow.probeCommand))
    private let stack: NSStackView
    private(set) var plate: Plate?
    let slider = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    let canvas = Canvas()
    private let recorder: Recorder
    var onKeyChange: (() -> Void)?

    init(name: String, topLeft: NSPoint, recorder: Recorder) {
        self.name = name
        self.recorder = recorder
        window = RecordingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        let scroll = NSTextView.scrollableTextView()
        textView = scroll.documentView as! NSTextView
        stack = NSStackView(views: [scroll, field, button, pressCount, command, slider, canvas])
        super.init()

        window.identifier = NSUserInterfaceItemIdentifier(name)
        window.title = name
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.onFirstResponderChange = { [weak self] responder in
            guard let self else { return }
            self.recorder.emit("firstResponder", ["win": self.name, "role": self.role(of: responder)])
        }
        window.onCommand = { [weak self] in
            guard let self else { return }
            self.recorder.emit("command", ["win": self.name])
        }
        button.target = self
        button.action = #selector(pressed)
        slider.target = self
        slider.action = #selector(slid)
        canvas.onEvent = { [weak self] event in
            guard let self else { return }
            self.recorder.emit("event", self.recorder.describe(event, at: "canvas"))
        }

        textView.delegate = self
        field.delegate = self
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
        // The content makes the window higher, so its place is set after the layout.
        window.layoutIfNeeded()
        window.setFrameTopLeftPoint(topLeft)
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

    /// In AppKit's global coordinates. Nil while a plate replaces the controls.
    var canvasFrame: NSRect? {
        canvas.window.map { $0.convertToScreen(canvas.convert(canvas.bounds, to: nil)) }
    }

    /// The button "Press", in the same coordinates.
    var buttonFrame: NSRect? {
        button.window.map { $0.convertToScreen(button.convert(button.bounds, to: nil)) }
    }

    @objc private func pressed() {
        presses += 1
        pressCount.stringValue = "Presses: \(presses)"
        recorder.emit("action", ["win": name, "control": "button"])
    }

    /// Shows a plain plate instead of the controls while there is a color or there are markers.
    func showPlate(markers: Bool, color: String?) {
        let frame = window.frame
        if markers || color != nil {
            let shown = plate ?? Plate()
            shown.color = color
            shown.hasMarkers = markers
            if plate == nil { window.contentView = shown }
            plate = shown
        } else if plate != nil {
            plate = nil
            window.contentView = stack
        }
        if window.frame != frame { window.setFrame(frame, display: false) }
        window.displayIfNeeded()
    }

    /// Centers from the top left of the window's frame.
    func markers() -> [[String: Any]] {
        guard let plate, plate.hasMarkers else { return [] }
        return zip(plate.markerRects, Plate.markerColors).map { rect, color in
            let place = plate.convert(rect, to: nil)
            return [
                "x": Double(place.midX), "y": Double(window.frame.height - place.midY),
                "side": Double(place.width), "color": color,
            ]
        }
    }

    /// A check box without a target beside the button "Command". Nothing else moves.
    func showCheckBox(_ on: Bool) {
        checkBox.removeFromSuperview()
        guard on else { return }
        checkBox.translatesAutoresizingMaskIntoConstraints = false
        stack.addSubview(checkBox)
        NSLayoutConstraint.activate([
            checkBox.leadingAnchor.constraint(equalTo: command.trailingAnchor, constant: 16),
            checkBox.centerYAnchor.constraint(equalTo: command.centerYAnchor),
        ])
        window.layoutIfNeeded()
    }

    /// A toolbar with one item that has no target of its own, like the button "Command". The top edge stays.
    func showToolbar(_ on: Bool) {
        let top = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        let toolbar = NSToolbar(identifier: "Probe")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = on ? toolbar : nil
        window.layoutIfNeeded()
        window.setFrameTopLeftPoint(top)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.toolbarCommand] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.toolbarCommand] }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = "Toolbar Command"
        item.image = NSImage(systemSymbolName: "circle", accessibilityDescription: "Toolbar Command")
        item.action = #selector(RecordingWindow.probeCommand)
        item.autovalidates = false
        item.isEnabled = true
        return item
    }

    func changeButton(_ operation: String, title: String?) -> Bool {
        switch operation {
        case "rename": button.title = title ?? "Renamed"
        case "remove": button.removeFromSuperview()
        case "replace", "restore":
            let place = stack.arrangedSubviews.firstIndex(of: button) ?? 2
            let fresh = NSButton(
                title: operation == "restore" ? "Press" : button.title, target: self, action: #selector(pressed))
            button.removeFromSuperview()
            stack.insertArrangedSubview(fresh, at: place)
            button = fresh
        default: return false
        }
        stack.layoutSubtreeIfNeeded()
        return true
    }

    func showControls(_ on: Bool) {
        extras.forEach { $0.removeFromSuperview() }
        extras = []
        (popUp, secure) = (nil, nil)
        guard on else { return }
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row")))
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        let rows = NSScrollView()
        rows.documentView = table
        rows.hasVerticalScroller = true
        let menu = NSPopUpButton(frame: .zero, pullsDown: false)
        menu.addItems(withTitles: ["First", "Second", "Third"])
        menu.target = self
        menu.action = #selector(picked)
        let password = NSSecureTextField(string: "")
        password.delegate = self
        extras = [rows, menu, password]
        extras.forEach(stack.addArrangedSubview)
        for view in [rows, password] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }
        rows.heightAnchor.constraint(equalToConstant: 60).isActive = true
        (popUp, secure) = (menu, password)
        table.reloadData()
        stack.layoutSubtreeIfNeeded()
    }

    func texts() -> [String: Any] {
        let selection = textView.selectedRange()
        var result: [String: Any] = [
            "textView": textView.string, "field": field.stringValue,
            "selection": ["location": selection.location, "length": selection.length],
        ]
        if let range = field.currentEditor()?.selectedRange {
            result["fieldSelection"] = ["location": range.location, "length": range.length]
        }
        if let secure { result["secureLength"] = secure.stringValue.utf16.count }
        return result
    }

    /// Locations count UTF-16 units.
    func setText(_ text: String?, control: String, location: Int?, length: Int, edit: Bool) -> [String: Any] {
        func fits(_ string: String) -> Bool {
            location.map { $0 >= 0 && length >= 0 && $0 + length <= string.utf16.count } ?? true
        }
        if control == "textView" {
            guard fits(text ?? textView.string) else { return ["error": "the range lies outside the text"] }
            if let text { textView.string = text }
            if edit { _ = window.makeFirstResponder(textView) }
            if let location { textView.setSelectedRange(NSRange(location: location, length: length)) }
            return ["ok": true]
        }
        guard let chosen = control == "field" ? field : control == "secure" ? secure : nil else {
            return ["error": "control is textView, field or, after controls, secure"]
        }
        guard fits(text ?? chosen.stringValue) else { return ["error": "the range lies outside the text"] }
        // The focus in a secure field turns on secure input, which ends a run.
        let takesFocus = edit || location != nil
        guard control == "field" || !takesFocus else { return ["error": "the secure field never gets the focus"] }
        if let text { chosen.stringValue = text }
        guard takesFocus else { return ["ok": true] }
        if chosen.currentEditor() == nil { _ = window.makeFirstResponder(chosen) }
        guard let editor = chosen.currentEditor() else { return ["error": "the field did not take the focus"] }
        if let location { editor.selectedRange = NSRange(location: location, length: length) }
        return ["ok": true]
    }

    func textDidChange(_ notification: Notification) {
        recorder.emit("text", ["win": name, "control": "textView", "length": textView.string.utf16.count])
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let changed = notification.object as? NSTextField else { return }
        recorder.emit("text", [
            "win": name, "control": changed === secure ? "secure" : "field", "length": changed.stringValue.utf16.count,
        ])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { 20 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        NSTextField(labelWithString: "Row \(row)")
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = (notification.object as? NSTableView)?.selectedRow ?? -1
        recorder.emit("action", ["win": name, "control": "table", "value": row])
    }

    @objc private func picked() {
        recorder.emit("action", ["win": name, "control": "popup", "value": popUp?.indexOfSelectedItem ?? -1])
    }

    private func changed(_ change: String) { recorder.emit("window", ["win": name, "change": change]) }

    func windowDidMiniaturize(_ notification: Notification) { changed("minimized") }
    func windowDidDeminiaturize(_ notification: Notification) { changed("restored") }
    func windowDidEnterFullScreen(_ notification: Notification) { recorder.emit("fullscreen", ["win": name, "on": true]) }
    func windowDidExitFullScreen(_ notification: Notification) { recorder.emit("fullscreen", ["win": name, "on": false]) }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { changed("fullScreenFailed") }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { changed("fullScreenFailed") }

    @objc private func slid() {
        recorder.emit("action", ["win": name, "control": "slider", "value": slider.doubleValue])
    }

    func windowDidBecomeKey(_ notification: Notification) {
        recorder.emit("key", ["win": name, "isKey": true, "order": recorder.order])
        onKeyChange?()
    }

    func windowDidResignKey(_ notification: Notification) {
        recorder.emit("key", ["win": name, "isKey": false, "order": recorder.order])
    }

    func windowDidBecomeMain(_ notification: Notification) {
        recorder.emit("main", ["win": name, "isMain": true])
    }

    func windowDidResignMain(_ notification: Notification) {
        recorder.emit("main", ["win": name, "isMain": false])
    }
}
