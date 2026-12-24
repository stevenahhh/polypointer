import Foundation
import SeatCore

/// Texts that change by themselves, by `Surroundings.changesByItself` or as the value of a progress
/// indicator. They would end references and approvals while nothing happened, so they neither count nor
/// are shown, and an item that nothing else names is refused. A date, a number or a count beside one
/// names nothing: "5 min ago, 3 unread" can become the next message.
///
/// A notification of a change is no sign of such a text: a list that shows another item in the same row
/// sends the same one.
enum PassingText {
    static let roles: Set<String> = ["AXProgressIndicator", "AXBusyIndicator"]

    private static let longest = 32

    /// What has no letters, a number with one or two words after it, such as "3 unread", and dates in
    /// English and Korean. A date in another language counts as a name.
    private static let dateOrNumber = {
        let month = "(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sept?(?:ember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\\.?"
        let forms = [
            "[^\\p{L}]+", "[0-9][0-9.,]*\\s?\\p{L}+(?: \\p{L}+)?", "today|yesterday|tomorrow|오늘|어제|내일",
            "(?:mon|tue|tues|wed|wednes|thu|thurs|fri|sat|satur|sun)(?:day)?\\.?", "[월화수목금토일]요일",
            "(?:[0-9]{4}년\\s?)?(?:[0-9]{1,2}월\\s?)?[0-9]{1,2}일",
            "(?:[0-9]{1,2} )?\(month)(?: [0-9]{1,2})?(?:,? [0-9]{4})?",
        ]
        // The pattern is a constant.
        return try! NSRegularExpression(pattern: "^\\s*(?:" + forms.joined(separator: "|") + ")\\s*$", options: .caseInsensitive)
    }()

    static func isDateOrNumber(_ text: String) -> Bool {
        let length = text.utf16.count
        return length <= longest && dateOrNumber.firstMatch(in: text, range: NSRange(location: 0, length: length)) != nil
    }
}

extension NodeContent {
    /// With what changes by itself as not known, so that it is no effect of an action.
    var withoutPassingTexts: NodeContent {
        var content = self
        if let label, Surroundings.changesByItself(label) {
            content.label = nil
            content.unread.insert(.label)
        }
        if let value, PassingText.roles.contains(role) || Surroundings.changesByItself(value.string) {
            content.value = nil
            content.unread.insert(.value)
        }
        return content
    }
}
