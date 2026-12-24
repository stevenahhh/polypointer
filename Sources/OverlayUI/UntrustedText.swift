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
        guard let whole = clean(raw), let raw else { return nil }
        func fits(_ text: String) -> Bool { (text as NSString).size(withAttributes: [.font: font]).width <= width }
        if !whole.hasSuffix(ellipsis), fits(whole) { return whole }
        let end = visible(raw.unicodeScalars.suffix(maxInputScalars)).text
        var tail = String(limited(String(end.reversed()), to: maxLength * 2 / 3).text.reversed())
        guard !tail.isEmpty else { return fit(whole, width: width, font: font) }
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
        func isTooWide(_ text: String) -> Bool { (text as NSString).size(withAttributes: [.font: font]).width > width }
        guard isTooWide(text) else { return text }
        var kept = text
        while !kept.isEmpty, isTooWide(kept + ellipsis) { kept.removeLast() }
        return kept + ellipsis
    }

    /// Puts cleaned text in quotation marks and cuts it so that all of it, with both marks, takes no more than
    /// `lines` lines of a label of this width. Marks of the text itself become apostrophes, so it does not
    /// seem to end its quote.
    static func quoted(_ text: String, width: CGFloat, lines: Int = 1, font: NSFont) -> (text: String, isCut: Bool) {
        var inner = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let isMark = scalar.properties.isQuotationMark
            if !isMark || inner.last != "'" { inner.append(isMark ? "'" : scalar) }
        }
        func quote(_ text: String) -> String { "\u{201C}\(isolated(text))\u{201D}" }
        func fits(_ text: String) -> Bool {
            let drawn = NSAttributedString(string: quote(text), attributes: NSTextField.boundedAttributes(font: font))
            // A label keeps 2 points free on both sides.
            guard lines > 1 else { return drawn.size().width <= width - 4 }
            let size = CGSize(width: width - 4, height: .greatestFiniteMagnitude)
            return drawn.boundingRect(with: size, options: .usesLineFragmentOrigin).height <= CGFloat(lines) * NSTextField.lineHeight(font) + 1
        }
        var kept = String(inner)
        if fits(kept) { return (quote(kept), kept.hasSuffix(ellipsis)) }
        while !kept.isEmpty, !fits(kept + ellipsis) { kept.removeLast() }
        return (quote(kept + ellipsis), true)
    }

    /// Keeps the direction of `text` from affecting the sentence it is placed in.
    static func isolated(_ text: String) -> String { "\u{2068}\(text)\u{2069}" }
}
