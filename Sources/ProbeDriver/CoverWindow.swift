import AppKit

/// An ordinary window of ProbeDriver that lies over window B, as a window of the person would.
@MainActor
final class CoverWindow {
    private let window: NSWindow

    /// `frame` counts from the top left of the main display.
    init(over frame: CGRect) {
        NSWindow.allowsAutomaticWindowTabbing = false
        let height = CGDisplayBounds(CGMainDisplayID()).height, grown = frame.insetBy(dx: -20, dy: -20)
        window = NSWindow(
            contentRect: CGRect(x: grown.minX, y: height - grown.maxY, width: grown.width, height: grown.height),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "ProbeDriver"
        window.isReleasedWhenClosed = false
        Run.atExit {
            // ProbeTarget gives the front back only while it is active itself.
            if let pid = Run.restorePid { _ = NSRunningApplication(processIdentifier: pid)?.activate(from: .current, options: []) }
        }
    }

    var number: Int { window.windowNumber }

    func bringForward() {
        NSApplication.shared.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

/// What the window server and AppKit say about the windows on the screen.
@MainActor
enum Screen {
    /// All windows on the screen, front to back.
    static func windows() -> [Int] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return (list as? [[CFString: Any]] ?? []).compactMap { $0[kCGWindowNumber] as? Int }
    }

    static func isInFront(_ one: Int, of other: Int, in windows: [Int]) -> Bool {
        guard let first = windows.firstIndex(of: one), let second = windows.firstIndex(of: other) else { return false }
        return first < second
    }

    /// The frame of a window, global with the origin at the top left. Nil unless `owner` owns it.
    static func frame(of window: Int, owner: pid_t) -> CGRect? {
        guard let id = CGWindowID(exactly: window), id != 0,
              let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?
                .first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }),
              (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == owner,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary
        else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    /// The event loop of AppKit, without which no window of this process receives a click. It must not
    /// start inside a block of the main queue, because then no later block would run.
    static func startAppKit() async {
        NSApplication.shared.setActivationPolicy(.accessory)
        await withCheckedContinuation { continuation in
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
                DispatchQueue.main.async { continuation.resume() }
                MainActor.assumeIsolated { NSApplication.shared.run() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    /// Looks every 5 ms until `condition` holds, at most `timeout` seconds.
    static func wait(_ timeout: Double, until condition: @MainActor () async -> Bool) async -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            if await condition() { return true }
            guard ProcessInfo.processInfo.systemUptime < end else { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
