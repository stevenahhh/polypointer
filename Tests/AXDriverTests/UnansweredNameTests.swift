import ApplicationServices
import SeatCore
import Testing
@testable import AXDriver

/// A name that the app answers with kAXErrorFailure is never safer than a name that is not there: what the person is told, and what the
/// risk rating reads of the target, can only get more careful.
@Suite struct UnansweredNameTests {
    private struct Area {
        let isInGroup: Bool
        let answers: [String: AXError]

        static let unanswered = [Area(isInGroup: true, answers: FakeApp.textView), Area(isInGroup: false, answers: FakeApp.textView)]
    }

    /// A dialog: a group with a button "Light" and a text, in a window whose title bar has three buttons that look alike. The text view
    /// is in the group, or in the window beside it.
    private func light(_ area: Area? = nil) async throws -> TargetSignals {
        let harness = Harness(), app = harness.app
        for id in Int32(40)...42 { app.addButton(id, nil) }
        app.add(50, "AXGroup")
        app.addButton(10, "Light", to: 50)
        app.add(20, "AXStaticText", value: .text("off"), to: 50)
        if let area { app.add(30, "AXTextArea", to: area.isInGroup ? 50 : FakeApp.root) { $0.answers = area.answers } }
        let ref = try await harness.observe().elements.first { $0.label == "Light" }!.ref
        return try await harness.signals(ref)
    }

    @Test func anElementInTheGroupOfTheTargetThatCannotNameItselfIsCountedAsNotShown() async throws {
        let alone = try await light(), beside = try await light(Area(isInGroup: true, answers: FakeApp.textView))
        #expect(beside.surroundings.texts == alone.surroundings.texts && beside.surroundingsWithValues.texts == alone.surroundingsWithValues.texts)
        #expect(beside.surroundings.leftOut == alone.surroundings.leftOut + 1)
        #expect(beside.surroundingsWithValues.leftOut == alone.surroundingsWithValues.leftOut + 1)
    }

    @Test func anElementThatHasNoNameAtAllIsNotCounted() async throws {
        let alone = try await light(), beside = try await light(Area(isInGroup: true, answers: [:]))
        #expect(beside.surroundings.leftOut == alone.surroundings.leftOut)
    }

    @Test func anElementOutsideTheGroupOfTheTargetChangesNothing() async throws {
        let alone = try await light(), outside = try await light(Area(isInGroup: false, answers: FakeApp.textView))
        #expect(outside.surroundings.texts == alone.surroundings.texts && outside.surroundings.leftOut == alone.surroundings.leftOut)
        #expect(outside.surroundingsWithValues.texts == alone.surroundingsWithValues.texts)
        #expect(outside.surroundingsWithValues.leftOut == alone.surroundingsWithValues.leftOut)
    }

    @Test func aTargetWhoseNameCannotBeReadIsATargetWithoutAName() async throws {
        let harness = Harness()
        harness.app.add(50, "AXGroup")
        harness.app.add(30, "AXTextArea", to: 50)
        let area = try await harness.observe().elements.first { $0.role == "AXTextArea" }!
        let found = try await harness.signals(area.ref)
        #expect(found.label == nil && found.role == "AXTextArea" && area.isNameUnanswered && area.label == nil)
    }

    @Test func anElementWithAnotherNameIsNoneThatCannotBeRead() async throws {
        let harness = Harness()
        harness.app.add(30, "AXTextArea") { $0.attributes.label = "Notes"; $0.answers = [:] }
        let area = try await harness.observe().elements.first { $0.role == "AXTextArea" }!
        #expect(area.label == "Notes" && !area.isNameUnanswered)
    }

    @Test func theTextAButtonShowsIsNotKnownWhenAPartOfItCannotNameItself() async throws {
        func button(_ answers: [String: AXError]) async throws -> TargetSignals {
            let harness = Harness()
            for id in Int32(40)...42 { harness.app.addButton(id, nil) }
            harness.app.addButton(10, "Save")
            harness.app.add(11, "AXStaticText", value: .text("Delete"), to: 10) { $0.answers = answers }
            return try await harness.signals(harness.observe().elements.first { $0.label == "Save" }!.ref)
        }
        #expect(try await button([:]).visibleText == "Delete")
        #expect(try await button(["AXDescription": .failure]).visibleText == nil)
        await #expect(throws: AXPerceptionError.staleElement) { try await button(["AXDescription": .cannotComplete]) }
    }
}
