import AppKit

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
