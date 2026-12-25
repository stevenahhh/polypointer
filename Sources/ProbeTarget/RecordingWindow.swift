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
