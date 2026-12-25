import AppKit

extension NSTextField {
    static func wrapping(_ text: String, font: NSFont, color: NSColor, width: CGFloat) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.textColor = color
        label.isSelectable = false
        label.lineBreakStrategy = .hangulWordPriority
        label.preferredMaxLayoutWidth = width
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    /// Of a line of untrusted text, whatever fonts the text needs.
    nonisolated static func lineHeight(_ font: NSFont) -> CGFloat { ceil(font.pointSize * 18 / 13) }

    nonisolated static func boundedAttributes(font: NSFont, color: NSColor = .labelColor) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight(font)
        paragraph.maximumLineHeight = lineHeight(font)
        paragraph.lineBreakStrategy = .hangulWordPriority
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    }

    /// For untrusted text. Bounded by its layout: a fixed line height and a maximum number of lines, so what
    /// is below stays on the display. What does not fit ends in an ellipsis.
    static func bounded(_ text: String, font: NSFont, color: NSColor, width: CGFloat, maxLines: Int) -> NSTextField {
        let label = wrapping("", font: font, color: color, width: width)
        label.attributedStringValue = NSAttributedString(string: text, attributes: boundedAttributes(font: font, color: color))
        label.maximumNumberOfLines = maxLines
        label.cell?.truncatesLastVisibleLine = true
        label.heightAnchor.constraint(lessThanOrEqualToConstant: CGFloat(maxLines) * lineHeight(font) + 2).isActive = true
        return label
    }
}
