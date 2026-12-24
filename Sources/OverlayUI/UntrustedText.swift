import Foundation

/// Makes text from apps, pages and agents safe to show on one line. It is data: it cannot add
/// lines, reorder the text around it, hide characters or push other text out of view.
enum UntrustedText {
    static let maxLength = 80
    /// Input past this many scalars is never read, so a huge title costs nothing.
    private static let maxScalars = 1000
    private static let maxStackedMarks = 3

    /// Nil when nothing visible is left.
    static func clean(_ raw: String?, maxLength: Int = maxLength) -> String? {
        guard let raw else { return nil }
        let head = raw.unicodeScalars.prefix(maxScalars)
        var truncated = head.endIndex != raw.unicodeScalars.endIndex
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
                marks += 1
                if marks > maxStackedMarks || kept.isEmpty { continue }
            default:
                marks = 0
            }
            if pendingSpace { kept.append(" ") }
            pendingSpace = false
            kept.append(scalar)
        }
        var text = String(kept)
        if text.count > maxLength {
            text = String(text.prefix(maxLength))
            truncated = true
        }
        guard !text.isEmpty else { return nil }
        return truncated ? text + "\u{2026}" : text
    }

    /// Keeps the direction of `text` from affecting the sentence it is placed in.
    static func isolated(_ text: String) -> String { "\u{2068}\(text)\u{2069}" }
}
