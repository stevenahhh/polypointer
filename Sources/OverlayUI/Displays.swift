import AppKit

/// A display in global coordinates: points, origin at the top left of the primary display. All
/// overlay logic uses these; only panels convert to AppKit's bottom-left origin.
struct Display: Equatable, Sendable {
    let id: CGDirectDisplayID
    let frame: CGRect
    let visibleFrame: CGRect
}

enum Displays {
    @MainActor static func current() -> [Display] {
        let screens = NSScreen.screens
        guard let primaryHeight = screens.first?.frame.height else { return [] }
        return screens.compactMap { screen in
            guard let id = screen.displayID else { return nil }
            return Display(
                id: id, frame: flip(screen.frame, primaryHeight: primaryHeight),
                visibleFrame: flip(screen.visibleFrame, primaryHeight: primaryHeight)
            )
        }
    }

    /// Converts between the two coordinate systems; applying it twice gives the input back.
    static func flip(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// The display that shows `point`, or the nearest one with the point moved onto it.
    static func locate(_ point: CGPoint, in displays: [Display]) -> (display: Display, point: CGPoint)? {
        displays.map { display -> (display: Display, point: CGPoint) in
            // The far edges belong to the neighboring display.
            let inside = CGPoint(
                x: min(max(point.x, display.frame.minX), display.frame.maxX - 1),
                y: min(max(point.y, display.frame.minY), display.frame.maxY - 1)
            )
            return (display, inside)
        }.min { distance($0.point, point) < distance($1.point, point) }
    }

    static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
