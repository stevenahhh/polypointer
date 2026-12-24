import AppKit
import Testing

/// Lays `view` out without a window: everything lies inside it, and no text is cut off or squeezed.
///
/// This also draws every picture into a directory:
///
///     POLY_RENDER_DIR=/some/directory swift test --filter RenderTests
@MainActor
func check(_ view: NSView, _ name: String, _ appearance: NSAppearance.Name) throws {
    view.appearance = NSAppearance(named: appearance)
    view.layoutSubtreeIfNeeded()
    func inspect(_ parent: NSView) throws {
        for child in parent.subviews {
            #expect(view.bounds.insetBy(dx: -1, dy: -1).contains(child.convert(child.bounds, to: view)), "\(name): \(child)")
            if let label = child as? NSTextField {
                let font = try #require(label.font)
                let shortest = min(label.stringValue.count, 3)
                #expect(label.bounds.width >= CGFloat(shortest) * font.pointSize / 4, "\(name) collapsed: \(label.stringValue)")
                let needed = label.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: label.bounds.width, height: 10_000)).height ?? 0
                #expect(label.bounds.height + 1 >= needed, "\(name) cuts off: \(label.stringValue)")
            }
            if !(child is NSControl) { try inspect(child) }
        }
    }
    try inspect(view)
    try Picture.save(Ground(under: view), "\(name)-\(Picture.suffix(appearance))")
}

@MainActor
enum Picture {
    private static var folder: URL? { ProcessInfo.processInfo.environment["POLY_RENDER_DIR"].map { URL(filePath: $0) } }

    static func suffix(_ appearance: NSAppearance.Name) -> String {
        switch appearance {
        case .aqua: "light"
        case .darkAqua: "dark"
        case .accessibilityHighContrastAqua: "light-contrast"
        default: "dark-contrast"
        }
    }

    static func save(_ view: NSView, _ name: String) throws {
        guard let folder else { return }
        let data = try #require(image(of: view).representation(using: .png, properties: [:]))
        let file = folder.appending(path: "\(name).png")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    /// In sRGB with two pixels to a point, whatever display is connected.
    static func image(of view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        drawLabelsOnce(in: view)
        let size = view.bounds.size
        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(2 * size.width), pixelsHigh: Int(2 * size.height), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )?.retagging(with: .sRGB))
        image.size = size
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    /// AppKit keeps a view inside every label, and `cacheDisplay` draws both, so the text would be darker than on
    /// the screen. That view shows itself again when it is hidden, but it keeps its opacity.
    private static func drawLabelsOnce(in view: NSView) {
        for child in view.subviews {
            if view is NSTextField { child.alphaValue = 0 }
            drawLabelsOnce(in: child)
        }
    }
}

/// The ground of a window. `cacheDisplay` draws only what a view itself draws.
@MainActor
private final class Ground: NSView {
    init(under view: NSView) {
        super.init(frame: CGRect(origin: .zero, size: view.frame.size))
        appearance = view.appearance
        view.setFrameOrigin(.zero)
        addSubview(view)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
    }
}
