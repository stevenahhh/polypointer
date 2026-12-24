import AppKit

/// Makes text from apps, pages and agents safe to show on one line. It is data: it cannot add
/// lines, reorder the text around it, hide characters or push other text out of view. Whatever is
/// cut leaves an ellipsis.
enum UntrustedText {
    static let maxLength = 80
    /// Some scripts join any number of scalars into one character, so scalars are limited as well.
    static let maxScalarsPerCharacter = 8
    /// Input past this many scalars, counted from the end in use, is never read: a huge title costs nothing.
    private static let maxInputScalars = 1000
    private static let maxStackedMarks = 3
    private static let ellipsis = "\u{2026}"

    /// Nil when nothing visible is left. The result has at most `maxLength` characters and twice
    /// as many scalars, plus the ellipsis.
    static func clean(_ raw: String?, maxLength: Int = maxLength) -> String? {
        guard let raw else { return nil }
        let head = raw.unicodeScalars.prefix(maxInputScalars)
        let (text, isReduced) = visible(head)
        let (kept, isShortened) = limited(text, to: maxLength)
        guard !kept.isEmpty else { return nil }
        let isCut = head.endIndex != raw.unicodeScalars.endIndex || isReduced || isShortened
        return isCut ? kept + ellipsis : kept
    }

    /// Like `clean`, but what does not fit is cut out of the middle, so a path keeps the name of
    /// the program at its end. The result also fits `width` when drawn with `font` on one line.
    static func cleanPath(_ raw: String?, width: CGFloat, font: NSFont) -> String? {
        cleanPath(raw) { ($0 as NSString).size(withAttributes: [.font: font]).width <= width }
    }

    private static func cleanPath(_ raw: String?, fits: (String) -> Bool) -> String? {
        guard let whole = clean(raw), let raw else { return nil }
        if !whole.hasSuffix(ellipsis), fits(whole) { return whole }
        let end = visible(raw.unicodeScalars.suffix(maxInputScalars)).text
        var tail = String(limited(String(end.reversed()), to: maxLength * 2 / 3).text.reversed())
        guard !tail.isEmpty else { return cut(whole, fits) }
        var head = limited(whole, to: maxLength / 3 - 1).text
        // Both ends shrink in proportion: the start says where the program is, the end what it is.
        while !fits(head + ellipsis + tail), !tail.isEmpty {
            if head.count * 2 > tail.count { head.removeLast() } else { tail.removeFirst() }
        }
        return head + ellipsis + tail
    }

    private static func visible(_ scalars: some Collection<Unicode.Scalar>) -> (text: String, isReduced: Bool) {
        var isReduced = false
        // Composed first, so decomposed Hangul (common in file names) is not taken for stacked marks.
        let composed = String(String.UnicodeScalarView(scalars)).precomposedStringWithCanonicalMapping
        var kept = String.UnicodeScalarView()
        var marks = 0
        var pendingSpace = false
        for scalar in composed.unicodeScalars {
            let properties = scalar.properties
            if properties.isWhitespace || scalar == "\u{2800}" {
                pendingSpace = !kept.isEmpty
                continue
            }
            if properties.isDefaultIgnorableCodePoint || properties.isBidiControl { continue }
            switch properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator:
                continue
            case .nonspacingMark, .enclosingMark:
                if kept.isEmpty { continue }
                marks += 1
                if marks > maxStackedMarks {
                    isReduced = true
                    continue
                }
            default:
                marks = 0
            }
            if pendingSpace { kept.append(" ") }
            pendingSpace = false
            kept.append(scalar)
        }
        return (String(kept), isReduced)
    }

    private static func limited(_ text: String, to maxLength: Int) -> (text: String, isShortened: Bool) {
        var result = String.UnicodeScalarView()
        var length = 0
        for character in text {
            let scalars = character.unicodeScalars.prefix(maxScalarsPerCharacter)
            guard length < maxLength, result.count + scalars.count <= 2 * maxLength else { return (String(result), true) }
            result.append(contentsOf: scalars)
            length += 1
            // The next character could join a shortened one and make it long again.
            if scalars.endIndex != character.unicodeScalars.endIndex { return (String(result), true) }
        }
        return (String(result), false)
    }

    /// Cuts cleaned text to a drawn width.
    static func fit(_ text: String, width: CGFloat, font: NSFont = .menuFont(ofSize: 0)) -> String {
        cut(text) { ($0 as NSString).size(withAttributes: [.font: font]).width <= width }
    }

    private static func cut(_ text: String, _ fits: (String) -> Bool) -> String {
        guard !fits(text) else { return text }
        var kept = text
        while !kept.isEmpty, !fits(kept + ellipsis) { kept.removeLast() }
        return kept + ellipsis
    }

    /// Puts cleaned text in quotation marks and cuts it so that all of it, with both marks, takes no more than
    /// `lines` lines of a label of this width.
    static func quoted(_ text: String, width: CGFloat, lines: Int = 1, font: NSFont) -> (text: String, isCut: Bool) {
        let kept = cut(text) { isDrawn(quote($0), width: width, lines: lines, font: font) }
        return (quote(kept), kept.hasSuffix(ellipsis))
    }

    /// The same for `raw` text whose end matters, which is cut out of the middle.
    static func quotedPath(_ raw: String?, width: CGFloat, lines: Int, font: NSFont) -> String {
        quote(cleanPath(raw) { isDrawn(quote($0), width: width, lines: lines, font: font) } ?? "")
    }

    /// Unicode calls none of these a quotation mark, but each can pass for one. No such list is ever complete, so
    /// nothing may rest on it.
    private static let lookAlikes = Set<UInt32>([
        0x60, 0xB4, 0x2C8, 0x2CA, 0x2CB, 0x2DD, 0x2EE, 0x374, 0x5F3, 0x5F4, 0x7F4, 0x7F5, 0x1FBD, 0x1FBF, 0x1FEF, 0x1FFD, 0x1FFE, 0x2057,
        0x3003, 0xA78B, 0xA78C,
    ]).union(0x2B9...0x2BD).union(0x2F4...0x2F6).union(0x2032...0x2037).union(0x275B...0x2760).union(0x276E...0x276F).union(0x1F676...0x1F678)

    /// Marks of the text itself become apostrophes, so it does not seem to end its quote.
    static func quote(_ text: String) -> String {
        var inner = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let isMark = scalar.properties.isQuotationMark || lookAlikes.contains(scalar.value)
            if !isMark || inner.last != "'" { inner.append(isMark ? "'" : scalar) }
        }
        return "\u{201C}\(isolated(String(inner)))\u{201D}"
    }

    private static func isDrawn(_ text: String, width: CGFloat, lines: Int, font: NSFont) -> Bool {
        let drawn = NSAttributedString(string: text, attributes: NSTextField.boundedAttributes(font: font))
        // A label keeps 2 points free on both sides.
        guard lines > 1 else { return drawn.size().width <= width - 4 }
        let size = CGSize(width: width - 4, height: .greatestFiniteMagnitude)
        return drawn.boundingRect(with: size, options: .usesLineFragmentOrigin).height <= CGFloat(lines) * NSTextField.lineHeight(font) + 1
    }

    /// Keeps the direction of `text` from affecting the sentence it is placed in.
    static func isolated(_ text: String) -> String { "\u{2068}\(text)\u{2069}" }
}
