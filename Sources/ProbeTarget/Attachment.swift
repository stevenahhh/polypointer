import AppKit

/// The one sheet, popover or menu that is open at a time.
@MainActor
final class Attachment: NSObject, NSPopoverDelegate, NSMenuDelegate {
    private let recorder: Recorder
    private var close: (() -> Void)?
    private var target = "none"
    private var what = ""

    init(recorder: Recorder) { self.recorder = recorder }

    func attach(_ what: String, to target: ProbeWindow, size: NSSize, color: String) -> Bool {
        guard close == nil, let content = target.window.contentView else { return false }
        self.target = target.name
        self.what = what
        let plate = Plate(frame: NSRect(origin: .zero, size: size))
        plate.color = color
        switch what {
        case "sheet":
            let sheet = NSWindow(contentRect: plate.frame, styleMask: [.titled], backing: .buffered, defer: false)
            sheet.isReleasedWhenClosed = false
            sheet.animationBehavior = .none
            sheet.contentView = plate
            let parent = target.window
            close = { parent.endSheet(sheet) }
            NotificationCenter.default.addObserver(
                self, selector: #selector(sheetChanged), name: NSWindow.didChangeOcclusionStateNotification, object: sheet)
            parent.beginSheet(sheet) { _ in sheet.orderOut(nil) }
            reportShown(sheet)
        case "popover":
            let popover = NSPopover()
            let controller = NSViewController()
            controller.view = plate
            popover.contentViewController = controller
            popover.contentSize = size
            popover.animates = false
            popover.behavior = .applicationDefined
            popover.delegate = self
            close = { popover.close() }
            popover.show(relativeTo: content.bounds, of: content, preferredEdge: .maxX)
        case "menu":
            let menu = NSMenu()
            menu.delegate = self
            let colored = NSMenuItem()
            colored.view = plate
            menu.addItem(colored)
            let item = NSMenuItem(title: "Choose", action: #selector(chosen), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            close = { menu.cancelTracking() }
            let middle = NSPoint(x: content.bounds.midX, y: content.bounds.midY)
            track { _ = menu.popUp(positioning: nil, at: middle, in: content) }
        case "popup":
            guard let button = target.popUp, let menu = button.menu else { return false }
            menu.delegate = self
            close = { menu.cancelTracking() }
            track { button.performClick(nil) }
        default: return false
        }
        return true
    }

    func detach() {
        close?()
        close = nil
    }

    /// A menu holds its caller until it closes. It is opened from the run loop and not from a block of
    /// the main queue, so that the queue, and with it the command channel, goes on meanwhile.
    private func track(_ open: @escaping @MainActor () -> Void) {
        (pendingMenu, orders) = (open, orders + 1)
        perform(#selector(openMenu), with: nil, afterDelay: 0)
    }

    private var pendingMenu: (@MainActor () -> Void)?
    private var orders = 0

    @objc private func openMenu() {
        guard let open = pendingMenu else { return }
        let order = orders
        pendingMenu = nil
        open()
        // While this menu closed, the next one can have been ordered already.
        if order == orders { close = nil }
    }

    /// For the self-check, with blocks in place of menus.
    static func check() -> Bool {
        let attachment = Attachment(recorder: Recorder(channel: nil, tag: 5) { _ in })
        var opened = 0, canClose = false
        attachment.track {
            opened += 1
            attachment.detach()
            attachment.close = {}
            attachment.track {
                opened += 1
                canClose = attachment.close != nil
            }
        }
        // Until the second one opens; the limit only ends a check that fails.
        let limit = Date(timeIntervalSinceNow: 5)
        while opened < 2, limit.timeIntervalSinceNow > 0 { RunLoop.main.run(mode: .default, before: limit) }
        let isGood = opened == 2 && canClose
        print("\(isGood ? "ok" : "FAILED"): menu: one that is ordered while the last one closes still opens, and can be closed")
        return isGood
    }

    @objc private func sheetChanged(_ notification: Notification) {
        if let sheet = notification.object as? NSWindow { reportShown(sheet) }
    }

    /// Once, as soon as the sheet can be seen.
    private func reportShown(_ sheet: NSWindow) {
        guard sheet.isVisible, sheet.occlusionState.contains(.visible) else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: sheet)
        opened()
    }

    private func opened() { recorder.emit("attached", ["win": target, "what": what]) }

    @objc private func chosen() { recorder.emit("action", ["win": target, "control": "menu"]) }

    func popoverDidShow(_ notification: Notification) { opened() }
    func menuWillOpen(_ menu: NSMenu) { opened() }
}
