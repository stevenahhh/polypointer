import Foundation

/// The texts that tell the person which item an action is about, such as the name in the row of a
/// Delete button. A driver gives them nearest first and never the value of a secure field. The prompt
/// shows them, and an approval holds only while they stay the same.
///
/// They are untrusted content of the app: shortened here, cleaned by whoever shows them, and never
/// logged. Descriptions and mirrors leave them out.
public struct Surroundings: Hashable, Sendable {
    public static let maxTexts = 3
    /// Counted in Unicode scalars, because a single character can hold any number of them. A longer text ends with an
    /// ellipsis, and never with a part of a number.
    public static let maxLength = 200

    /// The driver looked and there are none.
    public static let none = Surroundings([])
    /// They could not be read. An action that needs an approval is then not performed.
    public static let unknown = Surroundings(texts: nil, whole: 0)

    /// What to show, nearest first: empty when there are none, nil when they are not known.
    public let texts: [String]?
    /// The places in `texts` that only name a field, whose value is or may be secret. The person has to be told so.
    public let hiddenValues: Set<Int>
    /// How many texts and fields around the target are not in `texts`: there was no place, or nothing may be said of
    /// them. When `texts` is empty, those farther away count too, so only with 0 the app has no further text.
    public let leftOut: Int
    /// Stands for everything that was given, so a change behind a cut is noticed too.
    private let whole: Int
    /// How often texts are there of which none may go, by their hashes.
    private let kept: [Int: Int]

    /// Texts without a visible character are left out, and count as such when they name a field with a hidden value.
    public init(_ texts: [String], hiddenValues: Set<Int> = [], leftOut: Int = 0) {
        let all = texts.enumerated().map { (whole: $1, visible: Self.visible($1), isHidden: hiddenValues.contains($0)) }
        let given = all.filter { !$0.visible.isEmpty }
        self.init(
            texts: Self.shortened(given.map(\.visible)), whole: given.map(\.whole).hashValue,
            hiddenValues: Set(given.indices.prefix(Self.maxTexts).filter { given[$0].isHidden }),
            leftOut: leftOut + all.filter { $0.visible.isEmpty && $0.isHidden }.count
        )
    }

    private init(texts: [String]?, whole: Int, hiddenValues: Set<Int> = [], leftOut: Int = 0, kept: [Int: Int] = [:]) {
        self.texts = texts
        self.hiddenValues = hiddenValues
        self.leftOut = leftOut
        self.whole = whole
        self.kept = kept
    }

    /// The same texts to show, but standing for `fixed` as well, which must stay the same, and for `kept`, of
    /// which none may go while others may come. Only hashes of both are held.
    public func including(_ fixed: [String], keeping kept: [String] = []) -> Surroundings {
        guard texts != nil else { return .unknown }
        let counts = Dictionary(kept.map { ($0.hashValue, 1) }, uniquingKeysWith: +)
        return Surroundings(
            texts: texts, whole: [whole, fixed.hashValue].hashValue, hiddenValues: hiddenValues, leftOut: leftOut,
            kept: self.kept.merging(counts, uniquingKeysWith: +)
        )
    }

    /// Whether an approval that was given for `before` still counts for these. More texts that are left out do not end it.
    public func stillShows(_ before: Surroundings) -> Bool {
        texts == before.texts && hiddenValues == before.hiddenValues && whole == before.whole && before.kept.allSatisfy { (kept[$0.key] ?? 0) >= $0.value }
    }

    /// Of an action with two ends, such as a drag: the nearest texts of both take turns. Not known
    /// when one of them is not.
    public func joined(with other: Surroundings) -> Surroundings { .joined([self, other]) }

    /// The same for an action that reaches several controls.
    public static func joined(_ all: [Surroundings]) -> Surroundings {
        guard all.allSatisfy({ $0.texts != nil }) else { return .unknown }
        let turns = (0..<maxTexts).flatMap { place in
            all.compactMap { one in
                one.texts.flatMap { place < $0.count ? (text: $0[place], isHidden: one.hiddenValues.contains(place)) : nil }
            }
        }
        let leftOut = all.map(\.leftOut).reduce(max(turns.count - maxTexts, 0), +)
        let kept = all.reduce(into: [:]) { $0.merge($1.kept, uniquingKeysWith: +) }
        return Surroundings(
            texts: shortened(turns.map(\.text)), whole: all.map(\.whole).hashValue,
            hiddenValues: Set(turns.indices.prefix(maxTexts).filter { turns[$0].isHidden }), leftOut: leftOut, kept: kept
        )
    }

    /// Whether the whole text is a time that goes on by itself: seconds, minutes or hours ago or left, or a
    /// clock with seconds. Drivers leave such a text out before they give or compare surroundings, or it
    /// would void every approval. Everything else stays, also "10:30", "2 days ago" and a percentage,
    /// because it can be what tells two items apart.
    public static func changesByItself(_ text: String) -> Bool {
        let plain = visible(text).precomposedStringWithCanonicalMapping
        // Drivers ask this about every text of a window. Each form starts and ends with one of these, and only
        // a clock ends with a digit.
        guard let first = plain.unicodeScalars.first, let last = plain.unicodeScalars.last,
              "0123456789방약오aAjJ".unicodeScalars.contains(first), "0123456789금전후음wWoOtTgGmM".unicodeScalars.contains(last),
              !("0"..."9").contains(last) || plain.unicodeScalars.contains(":")
        else { return false }
        return plain.wholeMatch(of: korean) != nil || plain.wholeMatch(of: english) != nil || plain.wholeMatch(of: clock) != nil
    }

    // A literal is parsed again each time it is evaluated, so each is evaluated once. `Regex` is not `Sendable`
    // because it can hold closures. These hold none, and the library publishes the compiled form atomically.
    private nonisolated(unsafe) static let korean = #/\s*(방금(\s?전)?|(약\s?)?[0-9]+\s?(초|분|시간)\s?(전|후|남음))\s*/#
    private nonisolated(unsafe) static let english =
        #/\s*(just now|(about\s)?([0-9]+|an?)\s?(s|secs?|seconds?|m|mins?|minutes?|h|hrs?|hours?)\s(ago|left|remaining))\s*/#.ignoresCase()
    private nonisolated(unsafe) static let clock = #/\s*((오전|오후)\s?)?[0-9]{1,2}:[0-9]{2}:[0-9]{2}(\s?(am|pm))?\s*/#.ignoresCase()

    /// Without the characters that show nothing and with single spaces between words, so that neither
    /// uses up the length.
    private static func visible(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.unicodeScalars where !scalar.properties.isDefaultIgnorableCodePoint {
            if scalar.properties.isWhitespace || scalar == "\u{2800}" {
                pendingSpace = !kept.isEmpty
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned: continue
            // A mark shows nothing without a character that it stands on.
            case .nonspacingMark where kept.isEmpty, .enclosingMark where kept.isEmpty: continue
            default:
                if pendingSpace { kept.append(" ") }
                pendingSpace = false
                kept.append(scalar)
            }
        }
        return String(kept)
    }

    private static func shortened(_ texts: [String]) -> [String] {
        texts.prefix(maxTexts).map { WholeNumbers.cut($0, to: maxLength, keepsWords: true) }
    }
}

extension Surroundings: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var customMirror: Mirror { Mirror(self, children: ["count": texts?.count as Any], displayStyle: .struct) }

    public var description: String { texts.map { "surroundings(\($0.count) texts)" } ?? "surroundings(unknown)" }

    public var debugDescription: String { description }
}
