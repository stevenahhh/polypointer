/// The texts that tell the person which item an action is about, such as the name in the row of a
/// Delete button. A driver gives them nearest first and never the value of a secure field. The prompt
/// shows them, and an approval holds only while they stay the same.
///
/// They are untrusted content of the app: shortened here, cleaned by whoever shows them, and never
/// logged. Descriptions and mirrors leave them out.
public struct Surroundings: Hashable, Sendable {
    public static let maxTexts = 3
    /// Counted in Unicode scalars, because a single character can hold any number of them.
    public static let maxLength = 200

    /// The driver looked and there are none.
    public static let none = Surroundings([])
    /// They could not be read. An action that needs an approval is then not performed.
    public static let unknown = Surroundings(texts: nil, whole: 0)

    /// What to show, nearest first: empty when there are none, nil when they are not known.
    public let texts: [String]?
    /// Stands for everything that was given, so a change behind a cut is noticed too.
    private let whole: Int

    /// Texts without a visible character are left out.
    public init(_ texts: [String]) {
        let given = texts.map { (whole: $0, visible: Self.visible($0)) }.filter { !$0.visible.isEmpty }
        self.init(texts: Self.shortened(given.map(\.visible)), whole: given.map(\.whole).hashValue)
    }

    private init(texts: [String]?, whole: Int) {
        self.texts = texts
        self.whole = whole
    }

    /// Of an action with two ends, such as a drag: the nearest texts of both take turns. Not known
    /// when one of them is not.
    public func joined(with other: Surroundings) -> Surroundings {
        guard let texts, let others = other.texts else { return .unknown }
        let turns = (0..<Self.maxTexts).flatMap { place in
            [texts, others].filter { place < $0.count }.map { $0[place] }
        }
        return Surroundings(texts: Self.shortened(turns), whole: [whole, other.whole].hashValue)
    }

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
            default:
                if pendingSpace { kept.append(" ") }
                pendingSpace = false
                kept.append(scalar)
            }
        }
        return String(kept)
    }

    private static func shortened(_ texts: [String]) -> [String] {
        texts.prefix(maxTexts).map { String($0.unicodeScalars.prefix(maxLength)) }
    }
}

extension Surroundings: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var customMirror: Mirror { Mirror(self, children: ["count": texts?.count as Any], displayStyle: .struct) }

    public var description: String { texts.map { "surroundings(\($0.count) texts)" } ?? "surroundings(unknown)" }

    public var debugDescription: String { description }
}
