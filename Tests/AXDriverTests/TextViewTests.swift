import ApplicationServices
import SeatCore
import Testing
@testable import AXDriver

/// A plain text view answers kAXErrorFailure for its description and identifier, always (screen run 19). That is not a name that
/// is absent and not a name that is unread: it is the same answer at every look, and it has to be the same for the element to be the same.
@Suite struct TextViewTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    /// The three buttons of the title bar look alike, which makes the whole window one item, as it is on the screen.
    private func addForm() {
        for id in Int32(40)...42 { app.addButton(id, nil) }
        app.addButton(10, "Light")
        app.add(20, "AXStaticText", value: .text("off"))
        app.addField(30, "notes", caret: NSRange(location: 5, length: 0))
        app.change { $0.onPress = { _, state in state.change(20) { $0.value = .text("on") } } }
    }

    private func ref(_ role: String) async throws -> ElementRef {
        try await harness.observe().elements.first { $0.role == role && (role != "AXButton" || $0.label == "Light") }!.ref
    }

    @Test func aButtonBesideATextViewIsPressed() async throws {
        addForm()
        let button = try await ref("AXButton")
        #expect(try await harness.perform(.click(.element(button))).error == nil)
        #expect(app.pressed == [10])
    }

    @Test func aTextViewTakesATextInserted() async throws {
        addForm()
        let area = try await ref("AXTextArea")
        #expect(try await harness.perform(.typeText("x", into: .element(area))).error == nil)
        #expect(app.text(30) == "notesx")
    }

    @Test func aTextViewWhoseNameCannotBeReadIsTheSameAtTheNextLook() async throws {
        addForm()
        let area = try await ref("AXTextArea")
        #expect(try await harness.perform(.typeText("x", into: .element(area))).error == nil)
        #expect(try await harness.perform(.typeText("y", into: .element(area))).error == nil)
        #expect(app.text(30) == "notesxy")
    }

    @Test func aNameThatAppearsWhereNoneCouldBeReadIsAChange() async throws {
        addForm()
        let area = try await ref("AXTextArea")
        app.change { state in state.change(30) { $0.answers = [:]; $0.attributes.label = "Notes" } }
        #expect(try await harness.perform(.typeText("x", into: .element(area))).error == .notDispatched(.staleElement))
        #expect(app.text(30) == "notes")
    }

    @Test func aNameThatCanNoLongerBeReadIsAChange() async throws {
        addForm()
        app.change { state in state.change(30) { $0.answers = [:]; $0.attributes.label = "Notes" } }
        let area = try await ref("AXTextArea")
        app.change { state in state.change(30) { $0.answers = FakeApp.textView; $0.attributes.label = nil } }
        #expect(try await harness.perform(.typeText("x", into: .element(area))).error == .notDispatched(.staleElement))
        #expect(app.text(30) == "notes")
    }

    @Test func aNameThatCannotBeReadBesideAnElementWithNoNameIsAChange() async throws {
        addForm()
        app.change { state in state.change(30) { $0.answers = [:] } }
        let area = try await ref("AXTextArea")
        app.change { state in state.change(30) { $0.answers = FakeApp.textView } }
        #expect(try await harness.perform(.typeText("x", into: .element(area))).error == .notDispatched(.staleElement))
    }

    @Test(arguments: AbsenceTests.errors)
    func onlyTheAnswerFailureIsAStateOfItsOwn(number: AXError) async throws {
        addForm()
        app.change { state in state.change(30) { $0.answers = ["AXDescription": number, "AXIdentifier": number] } }
        let area = try await ref("AXTextArea")
        let isAnswered = AbsenceTests.absent.contains(number.rawValue) || number == .failure
        let found = try await harness.perform(.typeText("x", into: .element(area))).error
        #expect((found == nil) == isAnswered, "\(number.rawValue): \(String(describing: found))")
        if !isAnswered { #expect(found == .notDispatched(.staleElement)) }
    }

    @Test(arguments: AbsenceTests.errors)
    func aButtonBesideAnElementThatAnswersAnotherNumberIsPressedOnlyIfThatIsNoUnreadName(number: AXError) async throws {
        addForm()
        app.change { state in state.change(30) { $0.answers = ["AXDescription": number, "AXIdentifier": number] } }
        let button = try await ref("AXButton")
        let isAnswered = AbsenceTests.absent.contains(number.rawValue) || number == .failure
        let found = try await harness.perform(.click(.element(button))).error
        #expect((found == nil) == isAnswered, "\(number.rawValue): \(String(describing: found))")
    }

    @Test(arguments: AbsenceTests.errors)
    func anotherNumberAtTheNextLookIsAChange(number: AXError) async throws {
        addForm()
        let area = try await ref("AXTextArea")
        app.change { state in state.change(30) { $0.answers = ["AXDescription": number, "AXIdentifier": number] } }
        let isSame = number == .failure
        let found = try await harness.perform(.typeText("x", into: .element(area))).error
        #expect((found == nil) == isSame || AbsenceTests.absent.contains(number.rawValue) && found != nil, "\(number.rawValue): \(String(describing: found))")
    }
}
