import AppKit

/// Fonts after the text styles of the system. AppKit cannot give one view larger text, so tests set `scale`,
/// and a prompt that is too tall for its display is drawn with a smaller one.
struct TextStyles: Equatable {
    var scale: CGFloat = 1

    /// One point at the usual size of body text. Widths and gaps grow with the text.
    var unit: CGFloat { scale * NSFont.preferredFont(forTextStyle: .body).pointSize / 13 }

    func font(_ style: NSFont.TextStyle, _ weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: scale * NSFont.preferredFont(forTextStyle: style).pointSize, weight: weight)
    }
}
