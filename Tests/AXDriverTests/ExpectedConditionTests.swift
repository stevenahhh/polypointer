import ApplicationServices
import SeatCore
import Testing
@testable import AXDriver

/// A click that names the text it should lead to: beside a text view whose name is not answered, the text that appears proves the click, and
/// the absence of a text cannot be told while a name is not answered.
@Suite struct ExpectedConditionTests {
    private func press(_ condition: Condition, nameless: Bool) async throws -> Result<Delivery, ActionError> {
        let harness = Harness(), app = harness.app
        app.addButton(10, "Light")
        app.add(20, "AXStaticText", value: .text("off"))
        app.add(30, "AXTextArea", value: .text("notes")) { if nameless { $0.answers = [:] } }
        app.change { $0.onPress = { _, state in state.change(20) { $0.value = .text("on") } } }
        let ref = try await harness.ref("Light")
        return try await harness.perform(.click(.element(ref), expect: condition))
    }

    @Test(arguments: [true, false])
    func aTextThatAppearsProvesTheClickBesideATextView(nameless: Bool) async throws {
        #expect(try await press(Condition(.textPresent, text: "on")!, nameless: nameless).isVerified)
    }

    @Test func aTextThatGoesCannotBeToldToBeGoneWhileANameIsNotAnswered() async throws {
        let unanswered = try await press(Condition(.textAbsent, text: "off")!, nameless: false)
        #expect(unanswered.isUnverified)
        #expect(unanswered.summary?.contains("not met") == false)
        #expect(try await press(Condition(.textAbsent, text: "off")!, nameless: true).isVerified)
    }

    @Test func aTextThatDoesNotAppearIsNotProvenBesideATextView() async throws {
        #expect(try await press(Condition(.textPresent, text: "never")!, nameless: false).isUnverified)
    }

    /// A view with a name whose identifier is not answered: the identifier is no text, so it hides none. A name that is not answered does.
    private func absence(_ answers: [String: AXError], named: Bool) async throws -> (judged: Judgement, delivery: Result<Delivery, ActionError>) {
        let harness = Harness(), app = harness.app
        app.addButton(10, "Light")
        app.add(20, "AXStaticText", value: .text("off"))
        app.add(30, "AXTextArea", value: .text("notes")) { $0.answers = answers; if named { $0.attributes.label = "Notes" } }
        app.change { $0.onPress = { _, state in state.change(20) { $0.value = .text("on") } } }
        let ref = try await harness.ref("Light")
        let gone = Condition(.textAbsent, text: "never there")!
        let judged = try await within { try harness.driver.judge(gone, in: FakeApp.leased, root: FakeApp.element(FakeApp.root)) }
        return (judged, try await harness.perform(.click(.element(ref), expect: Condition(.textAbsent, text: "off"))))
    }

    @Test func aTextThatIsGoneIsToldGoneBesideAViewWhoseIdentifierIsNotAnswered() async throws {
        let found = try await absence(["AXIdentifier": .failure], named: true)
        #expect(found.judged == .holds)
        #expect(found.delivery.isVerified)
    }

    @Test func aTextThatIsGoneStaysUnknownBesideAViewWhoseNameIsNotAnswered() async throws {
        let found = try await absence(FakeApp.textView, named: false)
        #expect(found.judged == .unknown)
        #expect(found.delivery.isUnverified)
    }
}
