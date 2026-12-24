import AppKit

/// Where windows A, B and C start, derived from the visible frame of a display. The gates need B partly
/// covered by A, a part of B's canvas to the right of A, and C apart from both.
enum ProbeLayout {
    private static let width: CGFloat = 420
    /// The height with the controls of `controls`, so that a window that grows stays on the display.
    private static let tallest: CGFloat = 530
    /// How far B lies to the right of A and above it.
    private static let step: CGFloat = 60
    private static let gap: CGFloat = 40
    private static let largestMargin: CGFloat = 120
    private static let room = NSSize(width: 2 * width + step + gap, height: tallest + step)

    /// Top left corners in AppKit's coordinates. On a display without enough room, the windows leave it.
    static func corners(in visible: NSRect) -> [String: NSPoint] {
        func margin(_ free: CGFloat) -> CGFloat { min(largestMargin, max(0, (free / 2).rounded(.down))) }
        let left = visible.minX + margin(visible.width - room.width)
        let top = visible.maxY - margin(visible.height - room.height)
        return [
            "A": NSPoint(x: left, y: top - step), "B": NSPoint(x: left + step, y: top),
            "C": NSPoint(x: left + step + width + gap, y: top),
        ]
    }

    /// The largest frame inside of `visible` with edges on whole points. macOS puts windows only there, so a
    /// place between two points would never be reached.
    static func wholePoints(_ visible: NSRect) -> NSRect {
        let x = visible.minX.rounded(.up), y = visible.minY.rounded(.up)
        return NSRect(x: x, y: y, width: visible.maxX.rounded(.down) - x, height: visible.maxY.rounded(.down) - y)
    }

    static func missingRoom(in visible: NSRect) -> String? {
        if visible.width >= room.width, visible.height >= room.height { return nil }
        return "the windows need \(text(room)) points, the display shows \(text(visible.size))"
    }

    private static func text(_ size: NSSize) -> String { "\(Int(size.width)) x \(Int(size.height))" }
}
