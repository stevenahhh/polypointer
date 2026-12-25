import ApplicationServices
import Testing
@testable import AXDriver

/// The label of an element becomes unread in `attributes(from:)` and in `labelled`. Here for an element without a title of its own,
/// such as a group or a scroll area, which has no title element and no placeholder either.
@Suite struct LabelAbsenceTests {
    private func failed(_ error: AXError) -> AnyObject {
        var error = error
        return AXValueCreate(.axError, &error)!
    }

    private func unread(_ answers: [String: AnyObject], role: String = "AXGroup") throws -> Set<AXPart> {
        let none = failed(.noValue)
        let found: [String: AnyObject] = ["AXRole": role as NSString, "AXTitle": none, "AXDescription": none, "AXTitleUIElement": none, "AXPlaceholderValue": none]
            .merging(answers) { $1 }
        return try LiveAccessibilityCalls().labelled(LiveAccessibilityCalls.attributes(from: found), from: found).unread
    }

    @Test(arguments: AbsenceTests.errors)
    func anElementWithoutATitleIsUnreadOnlyWhenTheAppDoesNotSayThatItHasNone(error: AXError) throws {
        let isUnread = !AbsenceTests.absent.contains(error.rawValue)
        for name in ["AXTitle", "AXDescription", "AXTitleUIElement", "AXPlaceholderValue"] {
            #expect(try unread([name: failed(error)]).contains(.label) == isUnread, "\(name) answers \(error.rawValue)")
        }
    }

    @Test func aNullIsNoAnswerToRefuse() throws {
        for name in ["AXTitle", "AXDescription", "AXTitleUIElement", "AXPlaceholderValue"] {
            #expect(try unread([name: kCFNull]).isEmpty, "\(name)")
        }
    }

    @Test func aTitleOfItsOwnIsNotUnreadWhateverTheOthersAnswer() throws {
        #expect(try unread(["AXTitle": "Press" as NSString, "AXPlaceholderValue": failed(.failure), "AXTitleUIElement": failed(.failure)], role: "AXButton").isEmpty)
    }
}
