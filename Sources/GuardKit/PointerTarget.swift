import AppKit
import SeatCore

/// Whether the events of a takeover still go where the person approved them. A swipe to another Space or
/// Mission Control puts something else under the pointer.
protocol PointerTarget: Sendable {
    /// Calls `changed` when another Space comes to the front.
    func watchSpace(_ changed: @escaping @Sendable () -> Void) -> any PersonWatch
    /// Whether an event at this point goes to the window or to a menu of its app. False when that is not known.
    func isOnTop(_ window: SeatCore.WindowRef, at point: CGPoint) -> Bool
}

/// One window on the screen, with nothing about its content.
struct ScreenWindow {
    let window: SeatCore.WindowRef
    let layer: Int
    let frame: CGRect
    let isVisible: Bool

    /// `windows` from front to back. The windows of this app are left out, because its seats let events
    /// through and its prompts refuse posted ones.
    static func isOnTop(_ target: SeatCore.WindowRef, at point: CGPoint, in windows: [ScreenWindow], ownPid: Int32) -> Bool {
        guard let top = windows.first(where: { $0.isVisible && $0.window.pid != ownPid && $0.frame.contains(point) }) else { return false }
        // Another window of the same app is not what the person approved. Its menus are, and have a layer.
        return top.window == target || top.window.pid == target.pid && top.layer != 0
    }
}

struct SystemPointerTarget: PointerTarget {
    private final class SpaceWatch: PersonWatch, @unchecked Sendable {
        /// Never changes after the watch began; the center is safe from any thread.
        private let observer: any NSObjectProtocol

        init(_ changed: @escaping @Sendable () -> Void) {
            observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: nil
            ) { _ in changed() }
        }

        var isSeeing: Bool { true }
        func stop() { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    func watchSpace(_ changed: @escaping @Sendable () -> Void) -> any PersonWatch { SpaceWatch(changed) }

    func isOnTop(_ window: SeatCore.WindowRef, at point: CGPoint) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] else { return false }
        let windows = list.compactMap { entry -> ScreenWindow? in
            guard let id = entry[kCGWindowNumber] as? UInt32, let pid = entry[kCGWindowOwnerPID] as? Int32,
                  let bounds = entry[kCGWindowBounds] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds)
            else { return nil }
            return ScreenWindow(
                window: SeatCore.WindowRef(pid: pid, windowID: id), layer: entry[kCGWindowLayer] as? Int ?? 0, frame: frame,
                isVisible: (entry[kCGWindowAlpha] as? Double ?? 1) > 0
            )
        }
        return ScreenWindow.isOnTop(window, at: point, in: windows, ownPid: getpid())
    }
}
