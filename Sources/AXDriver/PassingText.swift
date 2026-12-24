import Foundation

/// Texts that change by themselves. They would end references and approvals while nothing happened, so
/// they neither count nor are shown, and an item that nothing else tells apart is refused. A date, a
/// number or a count beside one tells nothing apart: "12:30, today" can become the next appointment.
///
/// Recognised are only the value of a progress indicator and a text that is nothing but a time of day,
/// a remaining or elapsed time, a relative time or a percentage. Other counters stay in, because a
/// number can also name something. A notification of a change does not count as a sign either: a list
/// that shows another item in the same row sends the same one.
enum PassingText {
    static let roles: Set<String> = ["AXProgressIndicator", "AXBusyIndicator"]

    private static let longest = 32
    private static let form = {
        let unit = "(?:s|secs?|seconds?|m|mins?|minutes?|h|hrs?|hours?|d|days?|w|weeks?|months?|y|years?)"
        let half = "(?:[ap]m|[ap]\\.m\\.)"
        let forms = [
            "[0-9]{1,3}(?:[.,][0-9]+)?\\s?%",
            "[-\u{2212}]?(?:(?:오전|오후)\\s?)?[0-9]{1,2}(?::[0-9]{2}){1,2}(?:\\s?\(half))?",
            "now|just now|방금(?: 전)?",
            "(?:an?|[0-9]{1,3})\\s?\(unit) ago|in (?:an?|[0-9]{1,3})\\s?\(unit)",
            "[0-9]{1,3}\\s?(?:초|분|시간|일|주|개월|달|년)\\s?(?:전|후)",
        ]
        return expression(forms)
    }()

    /// What has no letters, a number with one or two words after it, such as "3 unread", and dates in
    /// English and Korean. A date in another language counts as a name.
    private static let dateOrNumber = {
        let month = "(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sept?(?:ember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\\.?"
        return expression([
            "[^\\p{L}]+", "[0-9][0-9.,]*\\s?\\p{L}+(?: \\p{L}+)?", "today|yesterday|tomorrow|오늘|어제|내일",
            "(?:mon|tue|tues|wed|wednes|thu|thurs|fri|sat|satur|sun)(?:day)?\\.?", "[월화수목금토일]요일",
            "(?:[0-9]{4}년\\s?)?(?:[0-9]{1,2}월\\s?)?[0-9]{1,2}일",
            "(?:[0-9]{1,2} )?\(month)(?: [0-9]{1,2})?(?:,? [0-9]{4})?",
        ])
    }()

    private static func expression(_ forms: [String]) -> NSRegularExpression {
        // The patterns are constants.
        try! NSRegularExpression(pattern: "^\\s*(?:" + forms.joined(separator: "|") + ")\\s*$", options: .caseInsensitive)
    }

    static func hasForm(_ text: String) -> Bool { matches(text, form) }

    static func isDateOrNumber(_ text: String) -> Bool { matches(text, dateOrNumber) }

    private static func matches(_ text: String, _ expression: NSRegularExpression) -> Bool {
        let length = text.utf16.count
        return length <= longest && expression.firstMatch(in: text, range: NSRange(location: 0, length: length)) != nil
    }
}
