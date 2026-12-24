import CoreGraphics

/// A display as a log may show it. The identifier and the place serve to notice a change and stay out of the log.
struct Display: Equatable {
    let id: CGDirectDisplayID
    let bounds: CGRect
    let scale: Double
    /// 0 when macOS names none.
    let hz: Double
    let isMain: Bool

    /// The main one first, then from left to right.
    static func current() -> [Display] {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        guard CGGetActiveDisplayList(32, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { id in
            let mode = CGDisplayCopyDisplayMode(id), bounds = CGDisplayBounds(id)
            return Display(
                id: id, bounds: bounds, scale: mode.map { Double($0.pixelWidth) / Double(max(1, $0.width)) } ?? 0,
                hz: mode?.refreshRate ?? 0, isMain: CGDisplayIsMain(id) != 0)
        }.sorted { ($0.isMain ? 0 : 1, $0.bounds.minX) < ($1.isMain ? 0 : 1, $1.bounds.minX) }
    }

    static func detail(_ displays: [Display]) -> [String: Any] {
        ["count": displays.count, "displays": displays.map {
            ["width": Double($0.bounds.width), "height": Double($0.bounds.height), "scale": $0.scale, "hz": $0.hz, "main": $0.isMain]
                as [String: Any]
        }]
    }
}
