import ApplicationServices
import SeatCore
import Testing
@testable import AXDriver

/// Once a name that comes first is not answered, no name that comes later counts: the element has no name, whatever its placeholder says.
@Suite struct UnansweredOrderTests {
    private func failed(_ error: AXError) -> AnyObject {
        var error = error
        return AXValueCreate(.axError, &error)!
    }

    private func read(_ answers: [String: AnyObject]) throws -> AXAttributes {
        let none = failed(.noValue)
        let found: [String: AnyObject] = ["AXRole": "AXButton" as NSString, "AXTitle": none, "AXDescription": none, "AXTitleUIElement": none, "AXPlaceholderValue": none, "AXIdentifier": none]
            .merging(answers) { $1 }
        return try LiveAccessibilityCalls().labelled(LiveAccessibilityCalls.attributes(from: found), from: found)
    }

    @Test(arguments: ["AXTitle", "AXDescription", "AXTitleUIElement"])
    func aNameThatCannotBeAnsweredIsNotReplacedByThePlaceholder(hidden: String) throws {
        let found = try read([hidden: failed(.failure), "AXPlaceholderValue": "Search" as NSString])
        #expect(found.label == nil && found.unanswered == [.label] && found.unread.isEmpty, "\(hidden)")
    }

    @Test func aTitleThatCannotBeAnsweredIsNotReplacedByTheDescription() throws {
        let found = try read(["AXTitle": failed(.failure), "AXDescription": "Search" as NSString])
        #expect(found.label == nil && found.unanswered == [.label])
    }

    @Test func aPlaceholderIsTheNameWhenNothingBeforeItIsUnanswered() throws {
        let found = try read(["AXPlaceholderValue": "Search" as NSString])
        #expect(found.label == "Search" && found.unanswered.isEmpty && found.unread.isEmpty)
    }

    @Test(arguments: ["AXTitle", "AXDescription"])
    func aButtonWhoseFirstNameIsUnansweredHasNoNameForTheRatingAndTheAgent(hidden: String) async throws {
        let harness = Harness()
        harness.app.add(10, "AXButton") { $0.canPress = true; $0.answers = [hidden: .failure]; $0.texts = ["AXPlaceholderValue": "Search"] }
        let element = try await harness.observe().elements.first { $0.isNameUnanswered }
        let found = try await harness.signals(#require(element).ref)
        #expect(element?.label == nil && found.label == nil)
    }
}
