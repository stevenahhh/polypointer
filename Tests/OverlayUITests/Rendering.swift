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
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        let file = folder.appending(path: "\(name).png")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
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
