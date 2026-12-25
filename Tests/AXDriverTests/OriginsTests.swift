import ApplicationServices
import Testing
@_spi(ContentCase) @testable import AXDriver

/// Where the driver makes a part of an element unread, for the case that tells it of a real window.
@Suite struct OriginsTests {
    private func failed(_ error: AXError) -> AnyObject {
        var error = error
        return AXValueCreate(.axError, &error)!
    }

    private func origins(
        _ answers: [String: AnyObject], role: String = "AXGroup", value: Result<AXContent?, AXCallFailure> = .success(nil)
    ) throws -> [ContentCase.Origin] {
        let none = failed(.noValue)
        let found: [String: AnyObject] = ["AXRole": role as NSString, "AXTitle": none, "AXDescription": none, "AXTitleUIElement": none, "AXPlaceholderValue": none]
            .merging(answers) { $1 }
        return try LiveAccessibilityCalls().unreadOrigins(found: found, value: value)
    }

    @Test func anElementThatAnswersEverythingHasNone() throws {
        #expect(try origins([:]).isEmpty)
        #expect(try origins(["AXTitle": "Press" as NSString, "AXIdentifier": kCFNull], role: "AXButton").isEmpty)
    }

    @Test func aTitleThatCannotBeReadIsUnreadWhereTheAttributesAreRead() throws {
        #expect(try origins(["AXTitle": failed(.cannotComplete)]) == [.init(part: "label", place: "attributes(from:)")])
        #expect(try origins(["AXIdentifier": failed(.illegalArgument)]) == [.init(part: "identifier", place: "attributes(from:)")])
    }

    @Test func aNameThatTheAppAnswersWithFailureIsNamedAsUnansweredAndNotAsUnread() throws {
        #expect(try origins(["AXDescription": failed(.failure), "AXIdentifier": failed(.failure)])
            == [.init(part: "identifier", place: "attributes(from:)", state: "unanswered"), .init(part: "label", place: "attributes(from:)", state: "unanswered")])
    }

    @Test func aPlaceholderOrTitleElementThatCannotBeReadIsUnreadWhereAnElementIsNamed() throws {
        #expect(try origins(["AXPlaceholderValue": failed(.illegalArgument)]) == [.init(part: "label", place: "labelled")])
        #expect(try origins(["AXPlaceholderValue": failed(.failure)]) == [.init(part: "label", place: "labelled", state: "unanswered")])
        #expect(try origins(["AXTitleUIElement": failed(.cannotComplete)]) == [.init(part: "label", place: "labelled")])
    }

    @Test func aValueThatCannotBeReadIsUnreadWhereTheValueIsRead() throws {
        #expect(try origins([:], role: "AXTextField", value: .failure(AXCallFailure(.failure))) == [.init(part: "value", place: "value read")])
    }

    @Test func aTextThatChangesByItselfIsUnreadWhereItIsTakenAsProof() throws {
        #expect(try origins(["AXTitle": "10:30:05" as NSString], role: "AXStaticText") == [.init(part: "label", place: "PassingText.asProof")])
    }

    @Test func eachPartIsNamedOnceAtItsFirstPlace() throws {
        let found = try origins(["AXTitle": failed(.cannotComplete), "AXPlaceholderValue": failed(.failure)], value: .failure(AXCallFailure(.failure)))
        #expect(found == [.init(part: "label", place: "attributes(from:)"), .init(part: "value", place: "value read")])
    }
}
