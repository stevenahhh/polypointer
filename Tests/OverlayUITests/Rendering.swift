import AppKit
import Testing

/// Lays `view` out without a window: everything lies inside it, and no text is cut off or squeezed.
///
/// This also draws every picture into a directory, with an overview of each surface in `sheets`:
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
    try Picture.save(Ground(under: view), "\(name)-\(appearance.look)")
}

extension NSAppearance.Name {
    /// What the file names of the pictures say.
    var look: String {
        switch self {
        case .darkAqua: "dark"
        case .accessibilityHighContrastAqua: "contrast-light"
        case .accessibilityHighContrastDarkAqua: "contrast-dark"
        default: "light"
        }
    }
}

@MainActor
enum Picture {
    typealias Row = (caption: String, views: [NSView])

    /// The light and the dark look with Increase Contrast, in the places of the two looks of a row.
    static let increasedContrast: [NSAppearance.Name] = [.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]

    private static var folder: URL? { ProcessInfo.processInfo.environment["POLY_RENDER_DIR"].map { URL(filePath: $0) } }

    /// The same view in both languages, light and dark: one row of an overview.
    static func row(
        _ caption: String, _ name: String, appearances: [NSAppearance.Name] = [.aqua, .darkAqua], _ make: (_ language: String) -> NSView
    ) throws -> Row {
        var views: [NSView] = []
        for language in ["en", "ko"] {
            for appearance in appearances {
                let view = make(language)
                try check(view, "\(name)-\(language)", appearance)
                views.append(view)
            }
        }
        return (caption, views)
    }

    static func sheet(
        _ name: String, columns: [String] = ["English, light", "English, dark", "Korean, light", "Korean, dark"], rows: [Row]
    ) throws {
        guard folder != nil else { return }
        let gap: CGFloat = 16, captionWidth: CGFloat = 130
        let widths = columns.indices.map { column in rows.map { $0.views[column].frame.width }.max() ?? 0 }
        let sheet = Ground(NSColor(white: 0.8, alpha: 1), .zero)
        func caption(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            label.textColor = .black
            let height = label.sizeThatFits(NSSize(width: width, height: 10_000)).height
            label.frame = CGRect(x: x, y: y, width: width, height: height)
            sheet.addSubview(label)
            return height
        }
        var x = captionWidth + 2 * gap, y = gap
        for (column, text) in columns.enumerated() {
            _ = caption(text, x: x, y: y, width: widths[column])
            x += widths[column] + gap
        }
        y += 16 + gap
        for row in rows {
            var height = caption(row.caption, x: gap, y: y, width: captionWidth), left = captionWidth + 2 * gap
            for (column, view) in row.views.enumerated() {
                let ground = Ground(under: view)
                ground.setFrameOrigin(CGPoint(x: left, y: y))
                sheet.addSubview(ground)
                height = max(height, ground.frame.height)
                left += widths[column] + gap
            }
            y += height + gap
        }
        sheet.setFrameSize(CGSize(width: x, height: y))
        try save(sheet, "sheets/\(name)")
    }

    static func save(_ view: NSView, _ name: String) throws {
        guard folder != nil else { return }
        try write(try #require(image(of: view).representation(using: .png, properties: [:])), "\(name).png")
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

    static func write(_ data: Data, _ name: String) throws {
        guard let file = folder?.appending(path: name) else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }
}

/// A plain ground, because `cacheDisplay` draws only what a view itself draws.
@MainActor
private final class Ground: NSView {
    private let color: NSColor

    init(_ color: NSColor, _ size: CGSize) {
        self.color = color
        super.init(frame: CGRect(origin: .zero, size: size))
    }

    /// The ground of a window, in the appearance of `view`.
    convenience init(under view: NSView) {
        self.init(.windowBackgroundColor, view.frame.size)
        appearance = view.appearance
        view.setFrameOrigin(.zero)
        addSubview(view)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        bounds.fill()
    }
}
