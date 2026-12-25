import CoreGraphics

/// Where a cursor's mark and name tag sit around its point. The mark always touches the point;
/// it is mirrored and the tag is moved so that both stay on one display and tags do not overlap,
/// as long as one of the places tried allows that.
package struct CursorPlacement: Equatable, Sendable {
    static let markSize = CGSize(width: 15, height: 18)
    static let tagHeight: CGFloat = 20
    static let tagInset: CGFloat = 11
    static let rowStep: CGFloat = 22
    /// Room for the outline around both shapes.
    static let outline: CGFloat = 3

    let left: Bool
    let above: Bool
    /// How many tag rows further away the tag sits.
    let row: Int
    let tagWidth: CGFloat

    /// Both rectangles are relative to the point, with y growing downward.
    var mark: CGRect {
        CGRect(
            x: left ? -Self.markSize.width : 0, y: above ? -Self.markSize.height : 0,
            width: Self.markSize.width, height: Self.markSize.height
        )
    }

    var tag: CGRect {
        let distance = Self.markSize.height + CGFloat(row) * Self.rowStep
        return CGRect(
            x: left ? -Self.tagInset - tagWidth : Self.tagInset,
            y: above ? -distance - Self.tagHeight : distance,
            width: tagWidth, height: Self.tagHeight
        )
    }

    var bounds: CGRect { mark.union(tag).insetBy(dx: -Self.outline, dy: -Self.outline) }

    /// Whether mark and tag of a panel with these `bounds` lie on the display. The outline may cross the edge:
    /// the point itself can lie on it. Both rectangles are in the same coordinates.
    package static func isComplete(_ bounds: CGRect, on display: CGRect) -> Bool {
        display.contains(bounds.insetBy(dx: outline, dy: outline))
    }

    static func choose(at tip: CGPoint, tagWidth: CGFloat, on display: CGRect, avoiding tags: [CGRect]) -> CursorPlacement {
        let candidates = (0..<4).flatMap { row in
            [(false, false), (true, false), (false, true), (true, true)].map { left, above in
                CursorPlacement(left: left, above: above, row: row, tagWidth: tagWidth)
            }
        }
        let fitting = candidates.filter { isComplete($0.bounds.offsetBy(dx: tip.x, dy: tip.y), on: display) }
        return fitting.first { placement in
            let tag = placement.tag.offsetBy(dx: tip.x, dy: tip.y)
            return !tags.contains { $0.intersects(tag) }
        } ?? fitting.first ?? candidates[0]
    }
}

/// One glide between two points. Time is the display's; the first frame starts it.
struct CursorMotion: Equatable, Sendable {
    static let speed: CGFloat = 3000
    static let durations = 0.12...0.35

    let from: CGPoint
    let to: CGPoint
    var start: Double?

    var duration: Double {
        min(max(Double(Displays.distance(from, to) / Self.speed), Self.durations.lowerBound), Self.durations.upperBound)
    }

    /// The position at `time`, and whether the glide is over.
    func position(at time: Double) -> (point: CGPoint, finished: Bool) {
        guard let start else { return (from, false) }
        let progress = min(max((time - start) / duration, 0), 1)
        if progress >= 1 { return (to, true) }
        let rest = 1 - progress
        let eased = CGFloat(1 - rest * rest * rest)
        return (CGPoint(x: from.x + (to.x - from.x) * eased, y: from.y + (to.y - from.y) * eased), false)
    }
}
