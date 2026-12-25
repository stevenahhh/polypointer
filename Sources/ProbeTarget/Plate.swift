import AppKit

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
