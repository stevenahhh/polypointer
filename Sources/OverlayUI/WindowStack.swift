import CoreGraphics
import Foundation
import SeatCore

/// What the person sees of the windows: the ordinary ones on the screen, the front one first.
public struct WindowStack: Sendable {
    struct Entry: Sendable {
        let window: WindowRef
        let frame: CGRect
    }

    private let entries: [Entry]?

    init(_ entries: [Entry]?) { self.entries = entries }

    /// Every place counts as in view.
    public static let unknown = WindowStack(nil)

    /// Asks the window server. That needs no permission, because no title is read.
    public static func current() -> WindowStack {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[CFString: Any]] else { return .unknown }
        // The Dock, the menu bar, menus and the panels of this overlay lie above.
        let levels = 0..<Int(CGWindowLevelForKey(.dockWindow))
        return WindowStack(list.compactMap { entry in
            guard let id = entry[kCGWindowNumber] as? UInt32, let pid = entry[kCGWindowOwnerPID] as? Int32,
                  let layer = entry[kCGWindowLayer] as? Int, levels.contains(layer), entry[kCGWindowAlpha] as? Double != 0,
                  let frame = (entry[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) })
            else { return nil }
            return Entry(window: WindowRef(pid: pid, windowID: id), frame: frame)
        })
    }

    /// Whether `window` is what the person sees at `point`. Its edge belongs to it.
    func shows(_ window: WindowRef, at point: CGPoint) -> Bool {
        guard let entries else { return true }
        return entries.first { $0.frame.insetBy(dx: -1, dy: -1).contains(point) }?.window == window
    }
}
