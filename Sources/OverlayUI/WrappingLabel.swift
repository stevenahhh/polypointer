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

    /// For untrusted text. Bounded by its layout: a fixed line height, whatever fonts the text needs, and
    /// a maximum number of lines, so what is below stays on the display. What does not fit ends in an
    /// ellipsis.
    static func bounded(_ text: String, font: NSFont, color: NSColor, width: CGFloat, maxLines: Int) -> NSTextField {
        let lineHeight: CGFloat = 18
        let label = wrapping("", font: font, color: color, width: width)
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.lineBreakStrategy = .hangulWordPriority
        label.attributedStringValue = NSAttributedString(
            string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
        )
        label.maximumNumberOfLines = maxLines
        label.cell?.truncatesLastVisibleLine = true
        label.heightAnchor.constraint(lessThanOrEqualToConstant: CGFloat(maxLines) * lineHeight + 2).isActive = true
        return label
    }
}
