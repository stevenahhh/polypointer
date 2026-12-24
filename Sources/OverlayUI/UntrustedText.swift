import AppKit

/// Makes text from apps, pages and agents safe to show on one line. It is data: it cannot add
/// lines, reorder the text around it, hide characters or push other text out of view. Whatever is
/// cut leaves an ellipsis.
enum UntrustedText {
    static let maxLength = 80
    /// Some scripts join any number of scalars into one character, so scalars are limited as well.
    static let maxScalarsPerCharacter = 8
    /// Input past this many scalars is never read, so a huge title costs nothing.
    private static let maxInputScalars = 1000
    private static let maxStackedMarks = 3
    private static let ellipsis = "\u{2026}"

    /// Nil when nothing visible is left. The result has at most `maxLength` characters and twice
    /// as many scalars, plus the ellipsis.
    static func clean(_ raw: String?, maxLength: Int = maxLength) -> String? {
        guard let raw else { return nil }
        let head = raw.unicodeScalars.prefix(maxInputScalars)
        var isCut = head.endIndex != raw.unicodeScalars.endIndex
        // Composed first, so decomposed Hangul (common in file names) is not taken for stacked marks.
        let composed = String(String.UnicodeScalarView(head)).precomposedStringWithCanonicalMapping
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
                    isCut = true
                    continue
                }
            default:
                marks = 0
            }
            if pendingSpace { kept.append(" ") }
            pendingSpace = false
            kept.append(scalar)
        }

        var result = String.UnicodeScalarView()
        var length = 0
        for character in String(kept) {
            let scalars = character.unicodeScalars.prefix(maxScalarsPerCharacter)
            guard length < maxLength, result.count + scalars.count <= 2 * maxLength else {
                isCut = true
                break
            }
            result.append(contentsOf: scalars)
            length += 1
            // The next character could join a shortened one and make it long again.
            if scalars.endIndex != character.unicodeScalars.endIndex {
                isCut = true
                break
            }
        }
        guard !result.isEmpty else { return nil }
        return isCut ? String(result) + ellipsis : String(result)
    }

    /// Cuts cleaned text to the width it takes in a menu.
    static func fit(_ text: String, width: CGFloat) -> String {
        let font = NSFont.menuFont(ofSize: 0)
        func isTooWide(_ text: String) -> Bool { (text as NSString).size(withAttributes: [.font: font]).width > width }
        guard isTooWide(text) else { return text }
        var kept = text
        while !kept.isEmpty, isTooWide(kept + ellipsis) { kept.removeLast() }
        return kept + ellipsis
    }

    /// Keeps the direction of `text` from affecting the sentence it is placed in.
    static func isolated(_ text: String) -> String { "\u{2068}\(text)\u{2069}" }
}
