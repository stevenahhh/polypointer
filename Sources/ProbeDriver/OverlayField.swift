import AppKit

/// A plain area that takes clicks and does nothing with them.
final class FieldView: NSView {
    var onEnter: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func mouseEntered(with event: NSEvent) { onEnter?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 10, yRadius: 10)
        NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
        shape.fill()
        NSColor.controlAccentColor.setStroke()
        shape.lineWidth = 3
        shape.stroke()
    }
}

/// A small panel of the harness with a click area and an ordinary button.
@MainActor
final class ClickField: NSObject {
    let field = FieldView(frame: CGRect(x: 0, y: 50, width: 160, height: 100))
    let button = NSButton(title: "OK", target: nil, action: nil)
    private(set) var presses = 0
    private let panel: NSPanel

    override init() {
        panel = Self.makePanel(size: CGSize(width: 160, height: 150), style: [.borderless, .nonactivatingPanel])
        super.init()
        button.frame = CGRect(x: 20, y: 10, width: 120, height: 30)
        (button.target, button.action) = (self, #selector(pressed))
        panel.contentView?.addSubview(field)
        panel.contentView?.addSubview(button)
    }

    var windowNumber: Int { panel.windowNumber }

    /// Left of `frame`, or near the top left corner of the main display.
    func show(beside frame: CGRect) {
        let area = NSScreen.screens.first?.visibleFrame ?? .zero
        let x = frame.isEmpty ? area.minX + 40 : max(area.minX, frame.minX - panel.frame.width - 20)
        panel.setFrameOrigin(CGPoint(x: x, y: (frame.isEmpty ? area.maxY - 40 : frame.maxY) - panel.frame.height))
        panel.orderFrontRegardless()
    }

    func close() { panel.close() }

    /// A panel that takes clicks without activating ProbeDriver.
    static func makePanel(size: CGSize, style: NSWindow.StyleMask) -> NSPanel {
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: true)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return panel
    }

    @objc private func pressed() { presses += 1 }
}
