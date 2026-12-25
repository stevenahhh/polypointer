import AppKit
import SeatCore

/// Makes text from apps, pages and agents safe to show on one line. It is data: it cannot add
/// lines, reorder the text around it, hide characters or push other text out of view. Whatever is
/// cut leaves an ellipsis.
enum UntrustedText {
    static let maxLength = 80
    /// Some scripts join any number of scalars into one character, so scalars are limited as well.
    static let maxScalarsPerCharacter = 8
    /// Input past this many scalars that can be seen, counted from the end in use, is never read: a huge title costs
    /// nothing. Those that cannot be seen do not count, or enough of them would hide a word.
    private static let maxInputScalars = 1000
    private static let maxReadScalars = 10_000
    private static let maxStackedMarks = 3
    private static let ellipsis = "\u{2026}"

    /// Nil when nothing visible is left. The result has at most `maxLength` characters and twice
    /// as many scalars, plus the ellipsis.
    static func clean(_ raw: String?, maxLength: Int = maxLength) -> String? {
        guard let raw else { return nil }
        let (head, isAll) = read(raw.unicodeScalars), (text, isReduced) = visible(head)
        let (kept, isShortened) = limited(text, to: maxLength)
        guard !kept.isEmpty else { return nil }
        let isCut = !isAll || isReduced || isShortened
        return isCut ? kept + ellipsis : kept
    }

    /// Like `clean`, but what is too long loses its middle, so a path keeps the name of the program at its
    /// end. The result also fits `width` when drawn with `font` on one line.
    static func cleanPath(_ raw: String?, width: CGFloat, font: NSFont) -> String? {
        ends(raw, .path) { ($0 as NSString).size(withAttributes: [.font: font]).width <= width }
    }

    /// The same for the name of a control or a window, whose last word can be the one that matters.
    static func cleanName(_ raw: String?, maxLength: Int = maxLength) -> String? { ends(raw, .name, maxLength: maxLength) { _ in true } }

    /// What of a text stays when its middle goes.
    private enum Ends {
        /// Both ends matter. An ellipsis alone is easily missed, and many names have one of their own.
        case name
        /// The start says where the program is, the end what it is.
        case path

        var gap: String { self == .name ? " [\(ellipsis)] " : ellipsis }
        /// How much of what stays is the start.
        var start: Double { self == .name ? 1 / 2 : 1 / 3 }
    }

    private static func ends(_ raw: String?, _ kind: Ends, maxLength: Int = maxLength, fits: (String) -> Bool) -> String? {
        guard let raw else { return nil }
        let (front, isAll) = read(raw.unicodeScalars)
        let (text, isReduced) = visible(front), (kept, isShortened) = limited(text, to: maxLength)
        guard !kept.isEmpty else { return nil }
        let isWhole = isAll && !isShortened, whole = isReduced ? kept + ellipsis : kept
        if isWhole, fits(whole) { return whole }
        let back = isAll ? text : visible(read(raw.unicodeScalars.reversed()).scalars.reversed()).text
        if kind == .name, let words = wholeWords(text, isAll ? nil : back, gap: kind.gap, fits: { $0.count <= maxLength && fits($0) }) {
            return words
        }
        // Together not longer than the text, so nothing is shown twice.
        let room = isWhole ? kept.count : maxLength - kind.gap.count, start = Int(kind.start * Double(room))
        var head = limited(text, to: start).text, tail = String(limited(String(back.reversed()), to: room - start).text.reversed())
        func joined() -> String {
            (head.hasSuffix(" ") ? String(head.dropLast()) : head) + kind.gap + (tail.hasPrefix(" ") ? String(tail.dropFirst()) : tail)
        }
        while !fits(joined()), !(head.isEmpty && tail.isEmpty) {
            if tail.isEmpty || Double(head.count) > kind.start * Double(head.count + tail.count) { head.removeLast() } else { tail.removeFirst() }
        }
        guard kind == .name else { return joined() }
        while cutsNumber(head, text.dropFirst(head.count)) { head.removeLast() }
        while cutsNumber(back.dropLast(tail.count), tail) { tail.removeFirst() }
        return joined()
    }

    /// Whether a number goes on from one to the other, see `WholeNumbers`. More than this of both does not matter.
    private static func cutsNumber(_ left: some StringProtocol, _ right: some StringProtocol) -> Bool {
        let before = String(left.suffix(100)), text = before + right.prefix(100)
        guard !before.isEmpty, before.count < text.count else { return false }
        let place = text.index(text.startIndex, offsetBy: before.count)
        return WholeNumbers.ranges(in: text).contains { $0.lowerBound < place && place < $0.upperBound }
    }

    /// Between spaces, but a number whole and with the word after it, as in "1.5 million" and "1억 5000만원".
    private static func words(_ text: String) -> [Substring] {
        let numbers = WholeNumbers.ranges(in: text)
        var parts: [Substring] = [], start = text.startIndex
        for place in text.indices where text[place] == " " && !numbers.contains(where: { $0.contains(place) }) {
            if start < place { parts.append(text[start..<place]) }
            start = text.index(after: place)
        }
        if start < text.endIndex { parts.append(text[start...]) }
        return parts.reduce(into: []) { words, word in
            if let last = words.last, let end = last.last,
               end.isNumber || end.isLetter && last.first?.isNumber == true && word.first?.isNumber == true {
                words[words.count - 1] = text[last.startIndex..<word.endIndex]
            } else {
                words.append(word)
            }
        }
    }

    /// As many words of the start and of the end as fit. A part of a word can be another word, as "move" is of
    /// "remove", so words are broken only when this gives nil. `back` is the end of a text of which `front` is not all.
    private static func wholeWords(_ front: String, _ back: String?, gap: String, fits: (String) -> Bool) -> String? {
        let first = words(front), last = back.map(words) ?? first
        // At least one word is left out.
        let limit = back == nil ? first.count - 1 : .max
        func joined(_ head: Int, _ tail: Int) -> String? {
            guard head + tail <= limit, head <= first.count, tail <= last.count else { return nil }
            let text = first.prefix(head).joined(separator: " ") + gap + last.suffix(tail).joined(separator: " ")
            return fits(text) ? text : nil
        }
        guard var text = joined(1, 1) else { return nil }
        var head = 1, tail = 1, grows = true
        while grows {
            grows = false
            if let longer = joined(head, tail + 1) { (text, tail, grows) = (longer, tail + 1, true) }
            if let longer = joined(head + 1, tail) { (text, head, grows) = (longer, head + 1, true) }
        }
        return text
    }

    /// The first ones, without most of what cannot be seen: `visible` leaves out the rest of it.
    private static func read(_ scalars: some Sequence<Unicode.Scalar>) -> (scalars: [Unicode.Scalar], isAll: Bool) {
        var found: [Unicode.Scalar] = [], marks = 0
        for (place, scalar) in scalars.enumerated() {
            guard found.count < maxInputScalars, place < maxReadScalars else { return (found, false) }
            if isInvisible(scalar) || isSpace(scalar) && found.last.map(isSpace) == true { continue }
            marks = [.nonspacingMark, .enclosingMark].contains(scalar.properties.generalCategory) ? marks + 1 : 0
            // Some of them become one character with the letter.
            if marks <= 4 * maxStackedMarks { found.append(scalar) }
        }
        return (found, true)
    }

    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isWhitespace || scalar == "\u{2800}" }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        guard !isSpace(scalar) else { return false }
        if properties.isDefaultIgnorableCodePoint || properties.isBidiControl { return true }
        return switch properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    private static func visible(_ scalars: some Collection<Unicode.Scalar>) -> (text: String, isReduced: Bool) {
        var isReduced = false
        // Composed first, so decomposed Hangul (common in file names) is not taken for stacked marks.
        let composed = String(String.UnicodeScalarView(scalars)).precomposedStringWithCanonicalMapping
        var kept = String.UnicodeScalarView()
        var marks = 0
        var pendingSpace = false
        for scalar in composed.unicodeScalars {
            if isSpace(scalar) {
                pendingSpace = !kept.isEmpty
                continue
            }
            if isInvisible(scalar) { continue }
            switch scalar.properties.generalCategory {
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
    /// `lines` lines of a label of this width. `inner` is what stands between the marks.
    static func quoted(_ text: String, width: CGFloat, lines: Int = 1, font: NSFont) -> (text: String, inner: String) {
        let kept = cut(text) { isDrawn(quote($0), width: width, lines: lines, font: font) }
        return (quote(kept), withApostrophes(kept))
    }

    /// The same for a `raw` text around a target, on one line. Of a field, "label: value", the label gives way first, since
    /// the value can be an amount. The first colon ends the label: behind a later one could be only a part of the value.
    static func quotedField(_ raw: String?, width: CGFloat, font: NSFont) -> (text: String, inner: String) {
        func fits(_ text: String) -> Bool { isDrawn(quote(text), width: width, lines: 1, font: font) }
        var kept = ends(raw, .name, fits: fits) ?? ""
        if let whole = cleanName(raw, maxLength: maxInputScalars), !fits(whole), let colon = whole.range(of: ": ") {
            var label = whole[..<colon.lowerBound]
            func shortened() -> String { "\(label)\(ellipsis)\(whole[colon.lowerBound...])" }
            while !label.isEmpty, label.last == " " || cutsNumber(label, whole[label.endIndex...]) || !fits(shortened()) { label.removeLast() }
            if fits(shortened()) { kept = shortened() }
        }
        return (quote(kept), withApostrophes(kept))
    }

    /// The same for a `raw` path, without its middle where it is too long.
    static func quotedPath(_ raw: String?, width: CGFloat, lines: Int, font: NSFont) -> String {
        quote(ends(raw, .path) { isDrawn(quote($0), width: width, lines: lines, font: font) } ?? "")
    }

    /// And for a `raw` name.
    static func quotedName(_ raw: String?, width: CGFloat, lines: Int, font: NSFont) -> String {
        quote(ends(raw, .name) { isDrawn(quote($0), width: width, lines: lines, font: font) } ?? "")
    }

    /// Unicode calls none of these a quotation mark, but each can pass for one. No such list is ever complete, so
    /// nothing may rest on it.
    private static let lookAlikes = Set<UInt32>([
        0x60, 0xB4, 0x2C8, 0x2CA, 0x2CB, 0x2DD, 0x2EE, 0x374, 0x5F3, 0x5F4, 0x7F4, 0x7F5, 0x1FBD, 0x1FBF, 0x1FEF, 0x1FFD, 0x1FFE, 0x2057,
        0x3003, 0xA78B, 0xA78C,
    ]).union(0x2B9...0x2BD).union(0x2F4...0x2F6).union(0x2032...0x2037).union(0x275B...0x2760).union(0x276E...0x276F).union(0x1F676...0x1F678)

    static func quote(_ text: String) -> String { "\u{201C}\(isolated(withApostrophes(text)))\u{201D}" }

    /// In the place of its own quotation marks, so a text does not seem to end its quote.
    private static func withApostrophes(_ text: String) -> String {
        var inner = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let isMark = scalar.properties.isQuotationMark || lookAlikes.contains(scalar.value)
            if !isMark || inner.last != "'" { inner.append(isMark ? "'" : scalar) }
        }
        return String(inner)
    }

    /// Whether a label of this width shows all of `text` on so many lines.
    static func isDrawn(_ text: String, width: CGFloat, lines: Int, font: NSFont) -> Bool {
        let drawn = NSAttributedString(string: text, attributes: NSTextField.boundedAttributes(font: font))
        // A label keeps 2 points free on both sides.
        guard lines > 1 else { return drawn.size().width <= width - 4 }
        let size = CGSize(width: width - 4, height: .greatestFiniteMagnitude)
        return drawn.boundingRect(with: size, options: .usesLineFragmentOrigin).height <= CGFloat(lines) * NSTextField.lineHeight(font) + 1
    }

    /// Keeps the direction of `text` from affecting the sentence it is placed in.
    static func isolated(_ text: String) -> String { "\u{2068}\(text)\u{2069}" }
}
