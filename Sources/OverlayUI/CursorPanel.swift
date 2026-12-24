import AppKit
import QuartzCore

/// Draws a seat's mark and name tag. The tag carries the name, so color is never the only
/// distinction between seats.
final class CursorView: NSView {
    static let palette: [NSColor] = [
        NSColor(srgbRed: 0.09, green: 0.35, blue: 0.72, alpha: 1),
        NSColor(srgbRed: 0.68, green: 0.27, blue: 0.03, alpha: 1),
        NSColor(srgbRed: 0.05, green: 0.42, blue: 0.27, alpha: 1),
        NSColor(srgbRed: 0.52, green: 0.18, blue: 0.56, alpha: 1),
    ]
    private static let maxTagWidth: CGFloat = 180
    private static let tagPadding: CGFloat = 8

    private static var attributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        return [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ]
    }

    private let style: CursorStyle
    var placement: CursorPlacement { didSet { if placement != oldValue { needsDisplay = true } } }

    init(style: CursorStyle, placement: CursorPlacement, label: String) {
        self.style = style
        self.placement = placement
        super.init(frame: CGRect(origin: .zero, size: placement.bounds.size))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    static func tagWidth(_ style: CursorStyle) -> CGFloat {
        let width = (style.name as NSString).size(withAttributes: attributes).width
        return min(ceil(width) + 2 * tagPadding, maxTagWidth)
    }

    /// A plain kite whose sharp corner is the point. `point` places it, from (0, 0) to (1, 1).
    private static func kite(_ point: (CGFloat, CGFloat) -> CGPoint) -> NSBezierPath {
        let mark = NSBezierPath()
        mark.move(to: point(0, 0))
        mark.line(to: point(1, 0.55))
        mark.line(to: point(0.62, 0.68))
        mark.line(to: point(0.42, 1))
        mark.close()
        mark.lineJoinStyle = .round
        return mark
    }

    /// The mark of a seat's cursor for a line of text, centered on its capitals.
    static func mark(slot: Int, font: NSFont) -> NSImage {
        let height = ceil(font.pointSize * 1.1), size = CGSize(width: ceil(height * 0.9), height: height)
        let image = NSImage(size: size, flipped: true) { bounds in
            let area = bounds.insetBy(dx: 1, dy: 1)
            let mark = kite { CGPoint(x: area.minX + $0 * area.width, y: area.minY + $1 * area.height) }
            mark.lineWidth = 2
            NSColor.white.setStroke()
            mark.stroke()
            palette[slot % palette.count].setFill()
            mark.fill()
            return true
        }
        let below = (height - font.capHeight) / 2
        image.alignmentRect = CGRect(x: 0, y: below, width: size.width, height: height - below)
        return image
    }

    override func draw(_ dirtyRect: NSRect) {
        let bounds = placement.bounds
        let color = Self.palette[style.slot % Self.palette.count]
        let x: CGFloat = placement.left ? -1 : 1
        let y: CGFloat = placement.above ? -1 : 1
        let size = CursorPlacement.markSize
        func point(_ px: CGFloat, _ py: CGFloat) -> CGPoint {
            CGPoint(x: px * size.width * x - bounds.minX, y: py * size.height * y - bounds.minY)
        }
        let mark = Self.kite(point)
        let tagRect = placement.tag.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        let tag = NSBezierPath(roundedRect: tagRect, xRadius: 6, yRadius: 6)
        for shape in [mark, tag] {
            shape.lineWidth = 2
            NSColor.white.setStroke()
            shape.stroke()
            color.setFill()
            shape.fill()
        }
        let height = (style.name as NSString).size(withAttributes: Self.attributes).height
        let line = CGRect(x: tagRect.minX, y: tagRect.midY - height / 2, width: tagRect.width, height: height)
        // A name can contain characters taller than the tag.
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        tag.addClip()
        (style.name as NSString).draw(in: line.insetBy(dx: Self.tagPadding - 0.5, dy: 0), withAttributes: Self.attributes)
    }
}

/// A panel that never becomes key, never activates the app and stays visible while the app is
/// inactive.
final class OverlayPanel: NSPanel {
    init(level: NSWindow.Level, clickThrough: Bool) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        self.level = level
        ignoresMouseEvents = clickThrough
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        isOpaque = false
        backgroundColor = .clear
        animationBehavior = .none
        isExcludedFromWindowsMenu = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Moves to `frame`, given in global top-left coordinates.
    func move(to frame: CGRect, primaryHeight: CGFloat) {
        setFrame(Displays.flip(frame, primaryHeight: primaryHeight), display: true)
    }
}

final class CursorPanel: CursorSurface {
    let panel = OverlayPanel(level: .statusBar, clickThrough: true)
    private let style: CursorStyle
    private let label: String
    private var view: CursorView?

    init(style: CursorStyle, label: String) {
        self.style = style
        self.label = label
        panel.hasShadow = false
    }

    func show(at tip: CGPoint, placement: CursorPlacement) {
        if let view {
            view.placement = placement
        } else {
            let view = CursorView(style: style, placement: placement, label: label)
            panel.contentView = view
            self.view = view
        }
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return }
        panel.move(to: placement.bounds.offsetBy(dx: tip.x, dy: tip.y), primaryHeight: primaryHeight)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() { panel.orderOut(nil) }

    func close() { panel.close() }
}

final class DisplayLinkTicker: NSObject, FrameTicker {
    private var link: CADisplayLink?
    private var onFrame: (@MainActor (Double) -> Void)?

    var isRunning: Bool { link != nil }

    func start(on display: CGDirectDisplayID, onFrame: @escaping @MainActor (Double) -> Void) {
        stop()
        guard let screen = NSScreen.screens.first(where: { $0.displayID == display }) ?? NSScreen.screens.first else { return }
        self.onFrame = onFrame
        let link = screen.displayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        onFrame = nil
    }

    @objc private func frame(_ link: CADisplayLink) { onFrame?(link.targetTimestamp) }
}
