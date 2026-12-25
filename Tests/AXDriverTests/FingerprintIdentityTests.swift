import ApplicationServices
import SeatCore
import Testing
@testable import AXDriver

/// What an approval or a reference protects of a name that is not answered is that it stays not answered, for the element itself. That
/// does not depend on where the element is in the tree, so something that comes into the window elsewhere does not end it.
@Suite struct FingerprintIdentityTests {
    private func typeAfter(_ arrival: (FakeApp) -> Void, answers: [String: AXError]) async throws -> ActionError? {
        let harness = Harness(), app = harness.app
        app.add(60, "AXTable")
        for i in Int32(0)..<3 { app.add(70 + i, "AXRow", to: 60); app.add(80 + i, "AXStaticText", value: .text("Sender \(i)"), to: 70 + i) }
        app.add(62, "AXGroup"); app.add(63, "AXStaticText", value: .text("Status"), to: 62)
        app.add(64, "AXScrollArea"); app.addButton(10, "Delete")
        app.add(30, "AXTextArea", value: .text("Body"), to: 64) { $0.answers = answers; $0.settable = [.value, .selectedText]; $0.selection = NSRange(location: 4, length: 0) }
        _ = try await harness.observe()
        let target = try #require(harness.driver.references.reference(to: FakeApp.element(30), in: FakeApp.leased))
        arrival(app)
        return try await harness.perform(.typeText("x", into: .element(target))).error
    }

    @Test(arguments: [[:], FakeApp.textView] as [[String: AXError]])
    func aMailThatComesInDoesNotEndTheTypingIntoATextView(answers: [String: AXError]) async throws {
        #expect(try await typeAfter({ $0.add(300, "AXRow", to: 60); $0.add(301, "AXStaticText", value: .text("Sender 9"), to: 300) }, answers: answers) == nil)
    }

    @Test(arguments: [[:], FakeApp.textView] as [[String: AXError]])
    func aTextInAnotherGroupDoesNotEndTheTypingIntoATextView(answers: [String: AXError]) async throws {
        #expect(try await typeAfter({ $0.add(302, "AXStaticText", value: .text("Alice is typing"), to: 62) }, answers: answers) == nil)
    }

    @Test func aNameThatStopsAnsweringStillEndsIt() async throws {
        let found = try await typeAfter({ app in app.change { $0.change(30) { $0.answers = FakeApp.textView } } }, answers: [:])
        #expect(found == .notDispatched(.staleElement))
    }
}
