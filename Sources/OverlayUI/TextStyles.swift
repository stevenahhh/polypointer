import AppKit

extension NSColor {
    /// For small text of ours: at least 4.5 to 1, also in the box. The secondary label color of the system has
    /// 3.95 to 1 on a light ground.
    static let quietLabelColor = ink(0.62)

    /// For the line around the texts of an app: at least 3 to 1 on both of its sides. The separators of the system
    /// are fainter.
    static let boxBorderColor = ink(0.5)

    /// Black on light grounds and white on dark ones.
    private static func ink(_ alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            NSColor(white: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 1 : 0, alpha: alpha)
        }
    }
}

/// Fonts after the text styles of the system. AppKit cannot give one view larger text, so tests set `scale`,
/// and a prompt that is too tall for its display is drawn with a smaller one.
struct TextStyles: Equatable {
    var scale: CGFloat = 1
    /// How much of the usual space stays between the texts. It gives way before they become smaller.
    var spacing: CGFloat = 1

    /// One point at the usual size of body text. Widths and gaps grow with the text.
    var unit: CGFloat { scale * NSFont.preferredFont(forTextStyle: .body).pointSize / 13 }

    /// Space above or below a text.
    func gap(_ points: CGFloat) -> CGFloat { points * unit * spacing }

    func font(_ style: NSFont.TextStyle, _ weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: scale * NSFont.preferredFont(forTextStyle: style).pointSize, weight: weight)
    }

    /// A view as large as the text styles say, or smaller where there is no room for that, down to half the size.
    @MainActor
    static func largest<View: NSView>(within room: CGFloat?, _ make: (TextStyles) -> View) -> View {
        var styles = TextStyles(), view = make(styles)
        guard let room else { return view }
        for spacing in [0.8, 0.65, 0.5] where view.frame.height > room {
            styles.spacing = spacing
            view = make(styles)
        }
        // Margins and buttons do not shrink with the text, so one step is not enough. Small steps leave the text as
        // large as it can be.
        while view.frame.height > room, styles.scale > 0.5 {
            styles.scale *= min(room / view.frame.height, 0.995)
            view = make(styles)
        }
        return view
    }
}
