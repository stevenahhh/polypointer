import ApplicationServices
import Testing
@testable import AXDriver
@testable import SystemKit

/// What the live calls make of the answers of an app. No app is contacted.
@Suite struct LiveCallsTests {
    private func failed(_ error: AXError) -> AnyObject {
        var error = error
        return AXValueCreate(.axError, &error)!
    }

    private func parse(_ found: [String: AnyObject]) throws -> AXAttributes { try LiveAccessibilityCalls.attributes(from: found) }

    @Test func aFieldIsSecureUnlessItSaysOtherwise() throws {
        let role = "AXTextField" as NSString
        #expect(try parse(["AXRole": role, "AXSubrole": "AXSecureTextField" as NSString]).isSecure)
        #expect(try parse(["AXRole": role, "AXSubrole": failed(.cannotComplete)]).isSecure)
        #expect(try parse(["AXRole": role, "AXSubrole": failed(.failure)]).isSecure)
        #expect(try !parse(["AXRole": role, "AXSubrole": "AXSearchField" as NSString]).isSecure)
        for absent in [AXError.noValue, .attributeUnsupported] {
            #expect(try !parse(["AXRole": role, "AXSubrole": failed(absent)]).isSecure)
        }
        #expect(try !parse(["AXRole": role, "AXSubrole": kCFNull]).isSecure)
    }

    @Test func whatAnElementDoesNotTellIsUnknownAndWhatItLacksIsNot() throws {
        let role = "AXButton" as NSString, name = "Send" as NSString
        #expect(try parse(["AXRole": role, "AXTitle": failed(.noValue), "AXDescription": name]).label == "Send")
        #expect(try parse(["AXRole": role, "AXTitle": failed(.noValue), "AXEnabled": failed(.attributeUnsupported)]).unread.isEmpty)
        let found = try parse(["AXRole": role, "AXTitle": failed(.cannotComplete), "AXDescription": name, "AXEnabled": failed(.cannotComplete)])
        #expect(found.label == nil)
        #expect(found.unread == [.label, .isEnabled])
        let unanswered = try parse(["AXRole": role, "AXTitle": failed(.failure), "AXDescription": name, "AXEnabled": failed(.cannotComplete)])
        #expect(unanswered.label == nil && unanswered.unread == [.isEnabled] && unanswered.unanswered == [.label])
    }

    @Test func readsStatesAndFrames() throws {
        var origin = CGPoint(x: 1, y: 2)
        var size = CGSize(width: 3, height: 4)
        let found = try parse([
            "AXRole": "AXRow" as NSString, "AXTitle": "" as NSString, "AXDescription": "Inbox" as NSString,
            "AXEnabled": false as NSNumber, "AXSelected": true as NSNumber, "AXExpanded": failed(.attributeUnsupported),
            "AXDisclosing": true as NSNumber, "AXIdentifier": failed(.noValue),
            "AXPosition": AXValueCreate(.cgPoint, &origin)!, "AXSize": AXValueCreate(.cgSize, &size)!,
        ])
        #expect(found.label == "Inbox")
        #expect(!found.isEnabled)
        #expect(found.isSelected == true)
        #expect(found.isExpanded == true)
        #expect(found.identifier == nil)
        #expect(found.frame == CGRect(x: 1, y: 2, width: 3, height: 4))
    }

    @Test func anElementWithoutARoleCannotBeRead() {
        #expect(throws: AXCallFailure.cannotComplete) { try parse(["AXRole": failed(.cannotComplete)]) }
    }

    @Test func childrenAreToldApartFromTheirErrors() throws {
        let child = AXUIElementCreateApplication(9_999_999)
        func children(_ value: AnyObject) throws -> [AXElement] {
            try #require(LiveAccessibilityCalls.children(from: value, limit: 2)).get().elements
        }
        #expect(try children([child] as NSArray) == [AXElement(child)])
        #expect(try children(failed(.noValue)).isEmpty)
        #expect(try children(failed(.attributeUnsupported)).isEmpty)
        #expect(throws: AXCallFailure.cannotComplete) { try children(failed(.cannotComplete)) }
        #expect(throws: AXCallFailure.invalidElement) { try children(failed(.invalidUIElement)) }
        // More than are wanted are asked for in another way.
        #expect(LiveAccessibilityCalls.children(from: [child, child, child] as NSArray, limit: 2) == nil)
    }

    @Test func aProcessThatDoesNotExistIsAnErrorForEveryCall() {
        // Above the largest process identifier of macOS.
        let nobody: Int32 = 9_999_999
        let element = AXElement(AXUIElementCreateApplication(nobody))
        let calls = LiveAccessibilityCalls()
        #expect(throws: AXCallFailure.self) { try calls.attributes(of: element) }
        #expect(throws: AXCallFailure.self) { try calls.children(of: element, limit: 1) }
        #expect(throws: AXCallFailure.self) { try calls.attributesAndChildren(of: element, limit: 1) }
        #expect(throws: AXCallFailure.self) { try calls.focusedWindow(pid: nobody) }
        #expect(throws: AXCallFailure.self) { try calls.isFrontmost(pid: nobody) }
        #expect(throws: AXCallFailure.self) { _ = try calls.observeChanges(pid: nobody) {} }
    }

    /// AppKit would answer on this thread. Every function of `AccessibilityCalls` that asks an app is here.
    @Test func theOwnProcessIsNeverAsked() {
        let own = getpid(), element = AXElement(AXUIElementCreateApplication(own)), calls = LiveAccessibilityCalls()
        #expect(throws: AXCallFailure.ownProcess) { try calls.attributes(of: element) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.value(of: element) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.selection(of: element) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.children(of: element, limit: 1) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.attributesAndChildren(of: element, limit: 1) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.canPress(element) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.canSet(.selected, of: element) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.element(.parent, of: element) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.windows(pid: own) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.focusedWindow(pid: own) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.mainWindow(pid: own) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.focusedElement(pid: own) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.element(at: .zero, pid: own) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.isFrontmost(pid: own) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.selectedRows(of: element, limit: 1) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.isModal(element) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.press(element) }
        #expect(throws: AXCallFailure.ownProcess) { try calls.set(.selected, to: .number(1), of: element) }
        #expect(throws: AXCallFailure.ownProcess) { _ = try calls.observeChanges(pid: own) {} }
    }
}
