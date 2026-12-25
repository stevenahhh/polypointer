import Foundation

/// Where numbers stand in a text that has to be cut. A part of a number is another number, and so is one without its sign,
/// its currency or a word such as "thousand". So all of it is shown or nothing.
public enum WholeNumbers {
    // Compiled once. A class of Foundation, because the literals of Swift cannot look at what stands before a match.
    private static let pattern: NSRegularExpression = {
        let codes = "usd|krw|eur|jpy|gbp|cny|chf|aud|cad|hkd|nzd|sgd|inr|sek|nok|dkk|pln|czk|brl|mxn|try|rub|twd|thb|vnd"
        let words = "hundred|thousand|million|billion|trillion|lakh|crore|won|dollars?|euros?|pounds?|yen|yuan|cents?|percent|\(codes)"
        let korean = "[십백천만억조]+(?: ?(?:원|달러|유로|엔|위안))?|원|달러|유로|엔|위안|퍼센트|[十百千万億兆萬亿]+[円元]?|[円元]"
        let currency = "(?:(?<![a-z])(?:us|ca|au|hk|nz|r))?\\p{Sc}|(?<!\\p{Latin})(?:\(codes))(?![a-z])"
        // One sign can stand between the digits, as in "1,250,000", "1 250 000" and "110-234".
        let digits = "\\p{N}+(?:[^\\p{L}\\p{N}]\\p{N}+)*"
        // Written together a short unit or one letter belongs to it, as in "10GB" and "1.5M".
        let together = "(?:(?:\(korean)|(?:\(words)))+|[a-z]{1,3}(?![a-z])|\\p{L}|[%‰])?"
        // After a space only these short units count, since a single letter there is mostly a word.
        let units = "bn|bln|mn|tn|cr|[kmb]"
        let apart = "(?: ?(?:\(korean)|(?:\(words)|\(units))(?![a-z])|\\p{Sc}|%))*"
        let number = "\(digits)\(together)\(apart)"
        // A minus can be a word, and brackets make an amount negative.
        let sign = "(?:[-+\u{2212}\u{2013}\u{B1}]|(?<![a-z])minus(?![a-z])|마이너스|\(currency)) ?"
        let amount = "(?:\(sign))*\(number)(?: \(number))*"
        return try! NSRegularExpression(pattern: "\\(\(amount)\\)|\(amount)", options: .caseInsensitive)
    }()

    public static func ranges(in text: String) -> [Range<String.Index>] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
    }

    /// The start of a longer text with an ellipsis, together no longer than `length` scalars. With `keepsWords` it also ends
    /// with a whole word, if there is a space not far before the cut.
    public static func cut(_ text: String, to length: Int, keepsWords: Bool = false) -> String {
        let scalars = text.unicodeScalars
        guard scalars.count > length else { return text }
        var end = scalars.index(scalars.startIndex, offsetBy: length - 1)
        // What stands far behind the cut does not matter, and an app can send any length.
        let near = String(scalars.prefix(length + 100))
        let isInWord = scalars[end] != " " && scalars[scalars.index(before: end)] != " "
        if keepsWords, isInWord, let space = scalars[..<end].suffix(40).lastIndex(of: " ") { end = space }
        let place = scalars.distance(from: scalars.startIndex, to: end)
        let start = near.unicodeScalars.index(near.startIndex, offsetBy: place)
        let kept = ranges(in: near).first { $0.lowerBound < start && start < $0.upperBound }.map { near[..<$0.lowerBound] } ?? near[..<start]
        return String(kept.reversed().drop(while: { $0 == " " }).reversed()) + "\u{2026}"
    }
}
