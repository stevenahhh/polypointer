import ApplicationServices
import Testing
@testable import AXDriver

/// The name of an element is read from its title, description, title element and placeholder, and its identifier too. Each of them is
/// answered, absent, unanswered (kAXErrorFailure, as a plain text view does) or unread, and nothing else.
@Suite struct LabelAbsenceTests {
    private func failed(_ error: AXError) -> AnyObject {
        var error = error
        return AXValueCreate(.axError, &error)!
    }

    private func read(_ answers: [String: AnyObject], role: String = "AXGroup") throws -> AXAttributes {
        let none = failed(.noValue)
        let found: [String: AnyObject] = ["AXRole": role as NSString, "AXTitle": none, "AXDescription": none, "AXTitleUIElement": none, "AXPlaceholderValue": none, "AXIdentifier": none]
            .merging(answers) { $1 }
        return try LiveAccessibilityCalls().labelled(LiveAccessibilityCalls.attributes(from: found), from: found)
    }

    @Test(arguments: AbsenceTests.errors)
    func anElementWithoutATitleHasOneOfThreeStatesForItsName(error: AXError) throws {
        let isAbsence = AbsenceTests.absent.contains(error.rawValue)
        for name in ["AXTitle", "AXDescription", "AXTitleUIElement", "AXPlaceholderValue"] {
            let found = try read([name: failed(error)])
            #expect(found.unread.contains(.label) == (!isAbsence && error != .failure), "\(name) answers \(error.rawValue)")
            #expect(found.unanswered.contains(.label) == (error == .failure), "\(name) answers \(error.rawValue)")
            #expect(found.label == nil)
        }
    }

    @Test(arguments: AbsenceTests.errors)
    func anIdentifierHasOneOfThreeStatesToo(error: AXError) throws {
        let isAbsence = AbsenceTests.absent.contains(error.rawValue)
        let found = try read(["AXIdentifier": failed(error)])
        #expect(found.unread.contains(.identifier) == (!isAbsence && error != .failure), "\(error.rawValue)")
        #expect(found.unanswered.contains(.identifier) == (error == .failure), "\(error.rawValue)")
    }

    @Test(arguments: AbsenceTests.errors)
    func onlyTheNamingAttributesCanBeUnanswered(error: AXError) throws {
        for name in ["AXEnabled", "AXSelected", "AXExpanded"] {
            let found = try read([name: failed(error)])
            #expect(found.unanswered.isEmpty, "\(name) answers \(error.rawValue)")
            #expect(found.unread.isEmpty == AbsenceTests.absent.contains(error.rawValue), "\(name) answers \(error.rawValue)")
        }
        #expect(try read(["AXSubrole": failed(error)]).isSecure == !AbsenceTests.absent.contains(error.rawValue))
    }

    @Test func aNameThatCannotBeReadWinsOverOneThatWasNotAnswered() throws {
        let found = try read(["AXTitle": failed(.cannotComplete), "AXDescription": failed(.failure)])
        #expect(found.unread == [.label] && found.unanswered.isEmpty)
    }

    @Test func aNameThatWasFoundFirstIsNeverUnanswered() throws {
        #expect(try read(["AXTitle": "Press" as NSString, "AXDescription": failed(.failure)], role: "AXButton").unanswered.isEmpty)
        let found = try read(["AXPlaceholderValue": "Search" as NSString], role: "AXTextField")
        #expect(found.label == "Search" && found.unanswered.isEmpty && found.unread.isEmpty)
    }

    @Test func aNameThatCannotBeAnsweredIsNotReplacedByAPlaceholder() throws {
        let found = try read(["AXDescription": failed(.failure), "AXPlaceholderValue": "Search" as NSString], role: "AXTextField")
        #expect(found.label == nil && found.unanswered == [.label] && found.unread.isEmpty)
    }

    @Test func aNullIsNoAnswerToRefuse() throws {
        for name in ["AXTitle", "AXDescription", "AXTitleUIElement", "AXPlaceholderValue", "AXIdentifier"] {
            let found = try read([name: kCFNull])
            #expect(found.unread.isEmpty && found.unanswered.isEmpty, "\(name)")
        }
    }

    @Test func aTitleOfItsOwnIsNotUnreadWhateverTheOthersAnswer() throws {
        let found = try read(["AXTitle": "Press" as NSString, "AXPlaceholderValue": failed(.failure), "AXTitleUIElement": failed(.failure)], role: "AXButton")
        #expect(found.unread.isEmpty && found.unanswered.isEmpty && found.label == "Press")
    }
}
