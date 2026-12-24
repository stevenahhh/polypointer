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
    /// Roles whose number is a state that a person sets, and no measure that goes on by itself.
    private static let stateRoles: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXDisclosureTriangle"]
    /// With the half of the day, which goes on at noon.
    private static let number = expression("(?:(?:오전|오후)\\s?)?\\p{Nd}+(?:[.,:]\\p{Nd}+)*(?:\\s?(?:[ap]m\\b|[ap]\\.m\\.))?")
    /// The end of an English word that differs between one and many, as in "1 reply" and "2 replies".
    private static let ending = expression("(?<=\\p{L})(?:ies|y|es|e|(?<!s)s)\\b")

    private static func expression(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants.
        try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }

    /// What can prove an action. What changes by itself is not known, and numbers are all the same: "0:41",
    /// "41 of 90 MB", "1 item" and "11:59 AM" go on without an action too. Only the value of the target
    /// itself counts with its numbers, such as the one of a stepper. What goes on in other words still
    /// counts, such as "990 MB" and "1 GB", "1st" and "2nd", "1 person" and "2 people".
    func asProof(isTarget: Bool = false) -> NodeContent {
        var content = self
        if let label {
            if Surroundings.changesByItself(label) { content.unread.insert(.label) }
            content.label = content.unread.contains(.label) ? nil : Self.withoutNumbers(label)
        }
        guard let value else { return content }
        if PassingText.roles.contains(role) || Surroundings.changesByItself(value.string) {
            content.value = nil
            content.unread.insert(.value)
        } else if !isTarget, !Self.stateRoles.contains(role) {
            content.value = .text(Self.withoutNumbers(value.string))
        }
        return content
    }

    private static func withoutNumbers(_ text: String) -> String {
        func replace(_ expression: NSRegularExpression, in text: String, by template: String) -> String {
            expression.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: text.utf16.count), withTemplate: template)
        }
        let plain = replace(number, in: text, by: "#")
        return plain == text ? text : replace(ending, in: plain, by: "")
    }
}
