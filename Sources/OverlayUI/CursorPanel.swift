import AppKit
import QuartzCore

/// Draws a seat's mark and name tag. The tag carries the name, so color is never the only
/// distinction between seats.
final class CursorView: NSView {
    static let palette: [NSColor] = [
        NSColor(srgbRed: 0.08, green: 0.33, blue: 0.70, alpha: 1),
        NSColor(srgbRed: 0.60, green: 0.23, blue: 0.02, alpha: 1),
        NSColor(srgbRed: 0.04, green: 0.40, blue: 0.25, alpha: 1),
        NSColor(srgbRed: 0.52, green: 0.18, blue: 0.56, alpha: 1),
    ]
    static let stoppedColor = NSColor(srgbRed: 0.33, green: 0.33, blue: 0.35, alpha: 1)
    private static let maxTagWidth: CGFloat = 180
    private static let tagPadding: CGFloat = 8
    private static let symbolGap: CGFloat = 4

    private static var attributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        // The number stays in front of a name that reads from the right.
        paragraph.baseWritingDirection = .leftToRight
        return [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ]
    }

    var style: CursorStyle { didSet { if style != oldValue { needsDisplay = true } } }
    var placement: CursorPlacement { didSet { if placement != oldValue { needsDisplay = true } } }
    /// For Increase Contrast: a wider outline, and a dark line around it for light grounds.
    var isStrong: Bool { didSet { if isStrong != oldValue { needsDisplay = true } } }

    init(style: CursorStyle, placement: CursorPlacement, label: String, isStrong: Bool = false) {
        self.style = style
        self.placement = placement
        self.isStrong = isStrong
        super.init(frame: CGRect(origin: .zero, size: placement.bounds.size))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    static func tagWidth(_ style: CursorStyle) -> CGFloat {
        let width = (style.name as NSString).size(withAttributes: attributes).width
        let symbol = symbol(style.state).map { $0.size.width + symbolGap } ?? 0
        return min(ceil(width + symbol) + 2 * tagPadding, maxTagWidth)
    }

    private static func symbol(_ state: CursorStyle.State) -> NSImage? {
        let name: String? = switch state {
        case .idle, .acting: nil
        case .waiting: "hand.raised.fill"
        case .stopped: "stop.fill"
        }
        return name.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }?.withSymbolConfiguration(
            .init(pointSize: 11, weight: .semibold).applying(.init(paletteColors: [.white]))
        )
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
        let color = style.state == .stopped ? Self.stoppedColor : Self.palette[style.slot % Self.palette.count]
        let x: CGFloat = placement.left ? -1 : 1
        let y: CGFloat = placement.above ? -1 : 1
        let size = CursorPlacement.markSize
        func point(_ px: CGFloat, _ py: CGFloat) -> CGPoint {
            CGPoint(x: px * size.width * x - bounds.minX, y: py * size.height * y - bounds.minY)
        }
        let mark = Self.kite(point)
        let tagRect = placement.tag.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        let tag = NSBezierPath(roundedRect: tagRect, xRadius: 6, yRadius: 6)
        for (line, width) in isStrong ? [(NSColor.black, 6), (.white, 4)] : [(NSColor.white, CGFloat(2))] {
            line.setStroke()
            for shape in [mark, tag] {
                shape.lineWidth = width
                shape.stroke()
            }
        }
        color.setFill()
        for shape in [mark, tag] { shape.fill() }
        var left = tagRect.minX
        if let symbol = Self.symbol(style.state) {
            let place = CGPoint(x: left + Self.tagPadding, y: tagRect.midY - symbol.size.height / 2)
            symbol.draw(in: CGRect(origin: place, size: symbol.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            left += symbol.size.width + Self.symbolGap
        }
        let height = (style.name as NSString).size(withAttributes: Self.attributes).height
        let line = CGRect(x: left, y: tagRect.midY - height / 2, width: tagRect.maxX - left, height: height)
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
    /// How long an agent does nothing before its cursor steps back.
    static let restDelay: TimeInterval = 5

    let panel = OverlayPanel(level: .statusBar, clickThrough: true)
    var style: CursorStyle {
        didSet {
            view?.style = style
            rest()
        }
    }
    private let label: String
    private var view: CursorView?
    /// Counts the changes of place, so an overtaken fade moves nothing any more.
    private var move = 0
    private var contrast: (any NSObjectProtocol)?

    init(style: CursorStyle, label: String) {
        self.style = style
        self.label = label
        panel.hasShadow = false
        contrast = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.view?.isStrong = Self.isStrong } }
    }

    private static var isStrong: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }

    func show(at tip: CGPoint, placement: CursorPlacement, fades: Bool) {
        move += 1
        guard fades, panel.isVisible else {
            panel.alphaValue = 1
            return put(at: tip, placement)
        }
        let mine = move
        fade(to: 0, over: 0.1) { [weak self] in
            guard let self, move == mine else { return }
            put(at: tip, placement)
            fade(to: 1, over: 0.15)
        }
    }

    private func put(at tip: CGPoint, _ placement: CursorPlacement) {
        if let view {
            view.placement = placement
        } else {
            let view = CursorView(style: style, placement: placement, label: label, isStrong: Self.isStrong)
            view.wantsLayer = true
            panel.contentView = view
            self.view = view
            rest()
        }
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return }
        panel.move(to: placement.bounds.offsetBy(dx: tip.x, dy: tip.y), primaryHeight: primaryHeight)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func fade(to alpha: CGFloat, over duration: TimeInterval, then: @escaping @MainActor () -> Void = {}) {
        NSAnimationContext.runAnimationGroup {
            $0.duration = duration
            panel.animator().alphaValue = alpha
        } completionHandler: {
            MainActor.assumeIsolated(then)
        }
    }

    /// The window server dims the cursor by itself when the time has come, so nothing runs here until then.
    private func rest() {
        view?.layer?.removeAnimation(forKey: "rest")
        guard let layer = view?.layer, style.state == .idle || style.state == .stopped else { return }
        let dimming = CABasicAnimation(keyPath: "opacity")
        dimming.toValue = 0.5
        dimming.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + Self.restDelay
        dimming.duration = 0.3
        dimming.fillMode = .forwards
        dimming.isRemovedOnCompletion = false
        layer.add(dimming, forKey: "rest")
    }

    func hide() {
        move += 1
        panel.orderOut(nil)
    }

    func close() {
        move += 1
        if let contrast { NSWorkspace.shared.notificationCenter.removeObserver(contrast) }
        panel.close()
    }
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
