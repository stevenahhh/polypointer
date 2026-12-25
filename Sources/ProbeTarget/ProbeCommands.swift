import AppKit

/// Commands for the screen cases of the overlay, the accessibility driver and the capture driver. Frames are global points with the origin at the
/// top left of the main display, like those of the window server; points in a window have their origin
/// at the top left of its whole frame, title bar included. "ns" is CLOCK_MONOTONIC_RAW, which is
/// mach_continuous_time in nanoseconds; never log it as it is, because it shows when this Mac was started.
///
/// Transitions reply at once and write a "window" line {win, change} when they are over: minimized,
/// restored, fullScreenFailed; "fullscreen" {win, on}; "app" {change}: hidden, shown.
/// frame, markers, fill, restore and controls reply {ok, x, y, w, h, scale, windowNumber, visible, screens}.
///   key         {win}                     make that window key without activating the app
///   title       {win, title}
///   arrange     {win, like}               gives `win` the title and the frame of `like`
///   canvas      {win}                     the frame of the canvas
///   countClicks {win, on}                 accessibility sees the canvas, as a text "Clicks: 0" that counts
///   layout      {}                        number, frame and canvas of every window
///   prepare     {win, text, selection}    text and selection of the text view, which becomes first responder
///   yield       {pid}                     gives the front to that app
///   frame       {win, x, y, w, h}         no animation, may leave the screen; replies the frame really set
///   cover       {win, by}                 put `by` over all of `win`; replies whether it is covered
///   swap        {win, with}               the two windows trade frames
///   screens     {}                        id, frame, visible (without menu bar and Dock), scale, pixelWidth, nativePixelWidth, scaled (null: unknown)
///   tabs        {op, win?, afterMs?}      open makes a new tab with the title and frame of the selected one, after
///               a while, so that a caller can look from before; closeNew closes it; join makes B and C tabs of one window, select {win} selects one, separate
///               gives both their frames back and A the keys; ok is false until the tab bar is gone, so repeat it then
///   markers     {win, on}                 plain content with five markers; replies center, size and color of each
///   fill        {win, color?}             plain content of one color "RRGGBB"; without color, the controls return
///   arm         {win, change, afterMs, backAfterMs?, dx?, dy?, dw?, dh?}   close, resize, resizeBack, move,
///               moveDisplay. Runs by itself and writes "changed" {win, change, back, beforeNs, afterNs}
///   disarm      {}                        drops what has not run yet
///   hide        {win, how}                minimize, hideApp
///   restore     {win}                     undoes hide, without activating. After a close it makes a new window
///                                         with a new number and the first look
///   fullscreen  {win, on}                 the other windows are then on another Space
///   attach      {win, what, w?, h?, color?}   sheet, popover, menu, popup (the menu of the pop-up button).
///               Writes "attached" {win, what} when it opens; `detach` {} closes it
///   button      {win, op, title?}         replace (equal title and frame), rename, remove, restore
///   secureField {win, on}                 the focus goes into a password field, which turns on secure event input,
///               for at most 1 s. Writes "secure" {on}. Keys that come meanwhile are thrown away and never told
///   controls    {win, on}                 adds a table, a pop-up button and a secure field
///   toolbar     {win, on}                 a toolbar with one item that has no target; replies like controls
///   checkBox    {win, on}                 a check box that has no target; replies like controls
///   text        {win}                     texts and selections; refused once a key without the tag arrived,
///               because it could be the owner's. Never log what it returns
///   setText     {win, control, text?, location?, length?, edit?}   textView, field or secure; edit gives it the focus
extension ProbeApp {
    func perform(_ name: String, _ command: [String: Any]) -> [String: Any] {
        layOut()
        switch name {
        case "screens": return ["screens": NSScreen.screens.map(Self.describe)]
        case "disarm":
            armed.forEach { $0.cancel() }
            armed = []
            return ["ok": true]
        case "detach":
            attachment.detach()
            return ["ok": true]
        case "layout":
            return ["ok": true, "windows": Dictionary(uniqueKeysWithValues: windows.map { target in
                (target.name, [
                    "number": target.window.windowNumber, "frame": Self.json(Self.flip(target.window.frame)),
                    "canvas": target.canvasFrame.map { Self.json(Self.flip($0)) } ?? NSNull(),
                    "button": target.buttonFrame.map { Self.json(Self.flip($0)) } ?? NSNull(),
                    "buttonAcceptsFirstMouse": target.button.acceptsFirstMouse(for: nil),
                ] as [String: Any])
            })]
        case "tabs":
            return tabs(command["op"] as? String, window(command["win"]), after: Self.number(command["afterMs"]) ?? 0)
        case "yield":
            guard let pid = command["pid"] as? Int, let app = NSRunningApplication(processIdentifier: pid_t(pid)) else {
                return ["error": "unknown pid"]
            }
            return ["ok": app.activate(from: .current, options: [])]
        case "restore":
            if let name = command["win"] as? String, closed.contains(name) { reopen(name) }
        default: break
        }
        guard let target = window(command["win"]) else {
            return ["error": command["win"] == nil ? "unknown command, or win is missing" : "unknown window"]
        }
        let window = target.window
        switch name {
        case "key":
            window.makeKeyAndOrderFront(nil)
            return ["ok": true]
        case "title":
            guard let title = command["title"] as? String else { return ["error": "title missing"] }
            window.title = title
            return ["ok": true]
        case "arrange":
            guard let like = self.window(command["like"]) else { return ["error": "unknown window"] }
            window.title = like.window.title
            window.setFrame(like.window.frame, display: true)
            layOut()
            return ["ok": window.frame == like.window.frame]
        case "canvas":
            guard let canvas = target.canvasFrame else { return ["error": "the canvas is not shown"] }
            return (Self.json(Self.flip(canvas)) as [String: Any]).merging(["ok": true]) { $1 }
        case "countClicks":
            target.canvas.countsClicks = command["on"] as? Bool ?? true
            return ["ok": true]
        case "prepare":
            guard let selection = command["selection"] as? [Int], selection.count == 2 else {
                return ["error": "selection is location and length"]
            }
            return target.setText(
                command["text"] as? String, control: "textView", location: selection[0], length: selection[1], edit: true)
        case "frame":
            guard let x = Self.number(command["x"]), let y = Self.number(command["y"]),
                  let w = Self.number(command["w"]), let h = Self.number(command["h"]), w > 0, h > 0
            else { return ["error": "x, y, w and h are needed"] }
            window.setFrame(Self.flip(NSRect(x: x, y: y, width: w, height: h)), display: true)
            return place(of: window)
        case "cover":
            guard let cover = self.window(command["by"]), cover !== target else { return ["error": "unknown cover"] }
            cover.window.setFrame(window.frame.insetBy(dx: -40, dy: -40), display: true)
            layOut()
            cover.window.order(.above, relativeTo: window.windowNumber)
            let order = NSApp.orderedWindows
            let isAbove = order.firstIndex(of: cover.window).flatMap { above in
                order.firstIndex(of: window).map { above < $0 }
            } ?? false
            return [
                "covered": isAbove && cover.window.isVisible && cover.window.frame.contains(window.frame),
                "coverFrame": Self.json(Self.flip(cover.window.frame)),
            ]
        case "swap":
            guard let other = self.window(command["with"]) else { return ["error": "unknown window"] }
            let frames = (window.frame, other.window.frame)
            window.setFrame(frames.1, display: true)
            other.window.setFrame(frames.0, display: true)
            layOut()
            return ["ok": window.frame == frames.1 && other.window.frame == frames.0]
        case "markers":
            target.showPlate(markers: command["on"] as? Bool ?? true, color: target.plate?.color)
            return place(of: window).merging(["markers": target.markers(), "background": Plate.background]) { $1 }
        case "fill":
            let color = command["color"] as? String
            if let color, Plate.parse(color) == nil { return ["error": "color is RRGGBB"] }
            target.showPlate(markers: target.plate?.hasMarkers ?? false, color: color)
            return place(of: window)
        case "arm": return arm(target, command)
        case "hide":
            switch command["how"] as? String {
            case "minimize": window.miniaturize(nil)
            case "hideApp": NSApp.hide(nil)
            default: return ["error": "how is minimize or hideApp"]
            }
            return ["ok": true]
        case "restore":
            if NSApp.isHidden { NSApp.unhideWithoutActivation() }
            if window.isMiniaturized { window.deminiaturize(nil) } else { window.orderFront(nil) }
            return place(of: window)
        case "fullscreen":
            guard let on = command["on"] as? Bool else { return ["error": "on missing"] }
            if window.styleMask.contains(.fullScreen) == on {
                recorder.emit("fullscreen", ["win": target.name, "on": on])
            } else {
                window.toggleFullScreen(nil)
            }
            return ["ok": true]
        case "attach":
            let size = NSSize(width: Self.number(command["w"]) ?? 200, height: Self.number(command["h"]) ?? 120)
            let isAttached = attachment.attach(
                command["what"] as? String ?? "", to: target, size: size, color: command["color"] as? String ?? "00FFFF")
            return isAttached ? ["ok": true] : ["error": "one is open already, or what is not sheet, popover, menu or popup"]
        case "button":
            return target.changeButton(command["op"] as? String ?? "", title: command["title"] as? String)
                ? ["ok": true] : ["error": "op is replace, rename, remove or restore"]
        case "secureField":
            if command["on"] as? Bool == true { return ["ok": secureEntry.open(in: window)] }
            secureEntry.close()
            return ["ok": true]
        case "controls":
            target.showControls(command["on"] as? Bool ?? true)
            return place(of: window)
        case "checkBox":
            target.showCheckBox(command["on"] as? Bool ?? true)
            return place(of: window)
        case "toolbar":
            target.showToolbar(command["on"] as? Bool ?? true)
            return place(of: window)
        case "text":
            guard recorder.untaggedKeyEvents == 0 else { return ["error": "a key without the tag arrived"] }
            return target.texts()
        case "setText":
            return target.setText(
                command["text"] as? String, control: command["control"] as? String ?? "",
                location: command["location"] as? Int, length: command["length"] as? Int ?? 0,
                edit: command["edit"] as? Bool ?? false)
        default: return ["error": "unknown command"]
        }
    }

    private func window(_ name: Any?) -> ProbeWindow? { windows.first { $0.name == name as? String } }

    /// Joins them explicitly: automatic tabs stay off, so no other window can become a tab.
    private func tabs(_ op: String?, _ target: ProbeWindow?, after: Double) -> [String: Any] {
        guard let a = window("A"), let b = window("B"), let c = window("C") else { return ["error": "a window is closed"] }
        var isDone = true
        switch op {
        case "join":
            guard framesBeforeTabs.isEmpty else { return ["error": "B and C are joined already"] }
            framesBeforeTabs = ["B": b.window.frame, "C": c.window.frame]
            b.window.addTabbedWindow(c.window, ordered: .above)
            isDone = b.window.tabbedWindows?.contains(c.window) == true
        case "select":
            guard !framesBeforeTabs.isEmpty, let target, let group = target.window.tabGroup, group.windows.count > 1 else {
                return ["error": "win is not a tab"]
            }
            group.selectedWindow = target.window
            isDone = group.selectedWindow === target.window
        case "open":
            guard !framesBeforeTabs.isEmpty, extraTab == nil else { return ["error": "B and C are not joined, or there is a new tab"] }
            let selected = b.window.tabGroup?.selectedWindow ?? b.window
            schedule(after) { [weak self] in
                guard let self else { return }
                let new = makeWindow("D")
                new.window.title = selected.title
                new.window.setFrame(selected.frame, display: true)
                extraTab = new
                selected.addTabbedWindow(new.window, ordered: .above)
                new.window.makeKeyAndOrderFront(nil)
                CATransaction.flush()
            }
        case "closeNew":
            guard let new = extraTab else { return ["error": "there is no new tab"] }
            isDone = b.window.tabbedWindows?.contains(new.window) == true
            new.window.close()
            extraTab = nil
        case "separate":
            guard let frameOfB = framesBeforeTabs["B"], let frameOfC = framesBeforeTabs["C"] else {
                return ["error": "B and C are not joined"]
            }
            extraTab?.window.close()
            extraTab = nil
            if b.window.tabbedWindows?.contains(c.window) == true { c.window.moveTabToNewWindow(nil) }
            layOut()
            b.window.setFrame(frameOfB, display: true)
            c.window.setFrame(frameOfC, display: true)
            layOut()
            for other in [c, b] { other.window.orderFront(nil) }
            a.window.makeKeyAndOrderFront(nil)
            let hasTabBar = [b, c].contains { ($0.window.tabbedWindows?.count ?? 0) > 1 || $0.window.tabGroup?.isTabBarVisible == true }
            isDone = !hasTabBar && b.window.frame == frameOfB && c.window.frame == frameOfC
            if isDone { framesBeforeTabs = [:] }
        default: return ["error": "op is join, select, open, closeNew or separate"]
        }
        layOut()
        return [
            "ok": isDone, "tabs": (b.window.tabbedWindows ?? []).map(\.title),
            "selected": b.window.tabGroup?.selectedWindow?.title ?? NSNull(),
            "frames": Dictionary(uniqueKeysWithValues: [b, c].map { ($0.name, Self.json(Self.flip($0.window.frame))) }),
        ]
    }

    private func arm(_ target: ProbeWindow, _ command: [String: Any]) -> [String: Any] {
        guard let change = command["change"] as? String, let after = Self.number(command["afterMs"]), after >= 0 else {
            return ["error": "change and afterMs are needed"]
        }
        let window = target.window
        let original = window.frame
        var changed = original
        switch change {
        case "close": break
        case "resize", "resizeBack":
            // The top left corner stays, so that only the size changes.
            changed.size.width += Self.number(command["dw"]) ?? 160
            changed.size.height += Self.number(command["dh"]) ?? 120
            changed.origin.y = original.maxY - changed.height
        case "move":
            changed.origin.x += Self.number(command["dx"]) ?? 80
            changed.origin.y -= Self.number(command["dy"]) ?? 0
        case "moveDisplay":
            guard let from = window.screen, let to = NSScreen.screens.first(where: { $0 != from }) else {
                return ["error": "no second display"]
            }
            changed.origin.x += to.visibleFrame.minX - from.visibleFrame.minX
            changed.origin.y += to.visibleFrame.maxY - from.visibleFrame.maxY
        default: return ["error": "unknown change"]
        }
        schedule(after) { [weak self] in
            self?.run(change, on: target, back: false) {
                if change == "close" { self?.close(target) } else { window.setFrame(changed, display: true) }
            }
        }
        if change != "close", let back = Self.number(command["backAfterMs"]) ?? (change == "resizeBack" ? 30 : nil) {
            schedule(after + back) { [weak self] in
                self?.run(change, on: target, back: true) { window.setFrame(original, display: true) }
            }
        }
        return ["ok": true]
    }

    /// The window server may show the change a little after `afterNs`; the flush keeps that short.
    private func run(_ change: String, on target: ProbeWindow, back: Bool, _ action: () -> Void) {
        let before = Self.now
        action()
        CATransaction.flush()
        recorder.emit("changed", [
            "win": target.name, "change": change, "back": back, "beforeNs": before, "afterNs": Self.now,
        ])
    }

    private func schedule(_ milliseconds: Double, _ action: @escaping @MainActor () -> Void) {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        let id = ObjectIdentifier(timer)
        timer.schedule(deadline: .now() + milliseconds / 1000, leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                action()
                self?.armed.removeAll { ObjectIdentifier($0) == id }
            }
        }
        armed.append(timer)
        timer.activate()
    }

    private static var now: Int { Int(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) }

    /// The frame as x, y, w and h, and what else a caller needs to find the window.
    private func place(of window: NSWindow) -> [String: Any] {
        layOut()
        let place: [String: Any] = [
            "ok": true, "scale": Double(window.backingScaleFactor),
            "windowNumber": window.windowNumber, "visible": window.isVisible,
            "screens": NSScreen.screens.filter { $0.frame.intersects(window.frame) }.map(Self.identifier),
        ]
        return place.merging(Self.json(Self.flip(window.frame))) { $1 }
    }

    /// Content that needs more room makes its window grow, but only in the next layout. So every frame
    /// is read after this.
    func layOut() { windows.forEach { $0.window.layoutIfNeeded() } }

    static func json(_ rect: NSRect) -> [String: Double] {
        ["x": Double(rect.minX), "y": Double(rect.minY), "w": Double(rect.width), "h": Double(rect.height)]
    }

    /// Between AppKit's bottom left origin and the window server's top left one, both ways.
    static func flip(_ rect: NSRect) -> NSRect {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

    private static func identifier(_ screen: NSScreen) -> Int {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue ?? 0
    }

    private static func describe(_ screen: NSScreen) -> [String: Any] {
        let id = CGDirectDisplayID(identifier(screen))
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
        let native = modes.first { $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 }?.pixelWidth
        let current = CGDisplayCopyDisplayMode(id)?.pixelWidth
        let scaled = native.flatMap { native in current.map { $0 != native } }
        return [
            "id": Int(id), "frame": json(flip(screen.frame)), "visible": json(flip(screen.visibleFrame)), "scale": Double(screen.backingScaleFactor),
            "pixelWidth": current ?? NSNull(), "nativePixelWidth": native ?? NSNull(), "scaled": scaled ?? NSNull(),
        ] as [String: Any]
    }
}

/// Plain content of one color, with five markers when asked. It has no constraints, so its window
/// takes every size.
final class Plate: NSView {
    /// Neither another window nor the desktop has it by chance, as a grey could.
    static let background = "4F9F9F"
    static let markerColors = ["FF0000", "00FF00", "0000FF", "FFFF00", "FF00FF"]
    private static let markerSide: CGFloat = 24

    var color: String? { didSet { needsDisplay = true } }
    var hasMarkers = false { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    /// Top left, top right, bottom left, bottom right, middle; far enough in to clear rounded corners.
    var markerRects: [NSRect] {
        let side = Self.markerSide
        let (right, bottom) = (bounds.width - 2 * side, bounds.height - 2 * side)
        let middle = NSPoint(x: ((bounds.width - side) / 2).rounded(), y: ((bounds.height - side) / 2).rounded())
        return [
            NSPoint(x: side, y: side), NSPoint(x: right, y: side), NSPoint(x: side, y: bottom),
            NSPoint(x: right, y: bottom), middle,
        ].map { NSRect(origin: $0, size: NSSize(width: side, height: side)) }
    }

    override func draw(_ dirtyRect: NSRect) {
        Self.parse(color ?? Self.background)?.setFill()
        bounds.fill()
        guard hasMarkers else { return }
        for (rect, color) in zip(markerRects, Self.markerColors) {
            Self.parse(color)?.setFill()
            rect.fill()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    static func parse(_ hex: String) -> NSColor? {
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        func part(_ shift: UInt32) -> CGFloat { CGFloat((value >> shift) & 0xFF) / 255 }
        return NSColor(srgbRed: part(16), green: part(8), blue: part(0), alpha: 1)
    }
}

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
