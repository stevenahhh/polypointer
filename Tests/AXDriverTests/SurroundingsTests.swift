import SeatCore
import Testing
@testable import AXDriver

@Suite struct SurroundingsTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    /// A row with a name and a button in cells of their own.
    private func addRow(_ id: Int32, _ name: String?, role: String = "AXRow") {
        app.add(id, role)
        app.add(id + 1, "AXCell", to: id)
        if let name { app.add(id + 2, "AXStaticText", value: .text(name), to: id + 1) }
        app.add(id + 3, "AXCell", to: id)
        app.addButton(id + 4, "Delete", to: id + 3)
    }

    private func deleteButtons() async throws -> [ElementRef] {
        try await harness.observe().elements.filter { $0.label == "Delete" }.map(\.ref)
    }

    private func press(_ ref: ElementRef) async throws -> ActionError? {
        try await harness.perform(.click(.element(ref))).error
    }

    private func signalsAreStale(_ ref: ElementRef) async throws -> Bool {
        do {
            _ = try await harness.signals(ref)
            return false
        } catch AXPerceptionError.staleElement {
            return true
        }
    }

    @Test(arguments: ["AXRow", "AXGroup"])
    func aRowReusedForOtherContentIsAnotherTarget(role: String) async throws {
        addRow(10, "Alice", role: role)
        addRow(20, "Carol", role: role)
        let refs = try await deleteButtons()
        #expect(try await !signalsAreStale(refs[0]))
        app.change { state in state.change(12) { $0.value = .text("Bob") } }
        #expect(try await signalsAreStale(refs[0]))
        #expect(try await press(refs[0]) == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
        #expect(harness.validity.events == 0)
        #expect(try await press(refs[1]) == nil)
        #expect(app.pressed == [24])
        let after = try await deleteButtons()
        #expect(after[0] != refs[0])
        #expect(after[1] == refs[1])
    }

    @Test func aRowReusedAfterTheAuthorizationIsNotPressed() async throws {
        addRow(10, "Alice")
        let ref = try await deleteButtons()[0]
        harness.validity.during(1) { [app] in app.change { state in state.change(12) { $0.value = .text("Bob") } } }
        _ = try await press(ref)
        #expect(app.pressed.isEmpty)
    }

    @Test func aRowNamedInAFieldIsToldByIt() async throws {
        addRow(10, nil)
        app.add(12, "AXTextField", value: .text("a.txt"), to: 11)
        let ref = try await deleteButtons()[0]
        app.change { state in state.change(12) { $0.value = .text("b.txt") } }
        #expect(try await press(ref) == .notDispatched(.staleElement))
    }

    @Test func aRowWithTheSameTextAtAnotherPlaceIsAnotherTarget() async throws {
        addRow(10, "Alice")
        let ref = try await deleteButtons()[0]
        addRow(20, "Alice")
        app.change { state in state.change(FakeApp.root) { $0.children = [20, 10] } }
        #expect(try await press(ref) == .notDispatched(.staleElement))
    }

    @Test func aListWithoutRowsIsToldByItsTexts() async throws {
        app.add(9, "AXGroup")
        app.add(10, "AXStaticText", value: .text("Alice"), to: 9)
        app.addButton(11, "Delete", to: 9)
        app.add(12, "AXStaticText", value: .text("Carol"), to: 9)
        app.addButton(13, "Delete", to: 9)
        let ref = try await deleteButtons()[0]
        app.change { state in state.change(10) { $0.value = .text("Bob") } }
        #expect(try await press(ref) == .notDispatched(.staleElement))
    }

    @Test func aRowThatNothingTellsFromAnotherIsNeverPressed() async throws {
        addRow(10, nil)
        addRow(20, nil)
        #expect(try await press(deleteButtons()[0]) == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
    }

    @Test func aRowThatWasNotReadCompletelyIsNeverPressed() async throws {
        let harness = Harness(limits: WindowTree.Limits(elements: 1500, depth: 64, childrenPerElement: 2))
        harness.app.add(10, "AXRow")
        harness.app.addButton(11, "Delete", to: 10)
        harness.app.add(12, "AXStaticText", value: .text("Alice"), to: 10)
        harness.app.add(13, "AXStaticText", value: .text("Smith"), to: 10)
        let result = try await harness.perform(.click(.element(harness.ref("Delete"))))
        #expect(result.error == .notDispatched(.staleElement))
        #expect(harness.app.pressed.isEmpty)
    }

    @Test func aTargetInNoListIgnoresTheTextAroundIt() async throws {
        app.addButton(10, "Go")
        app.add(11, "AXStaticText", value: .text("12:00"))
        let ref = try await harness.ref("Go")
        app.change { state in state.change(11) { $0.value = .text("12:01") } }
        #expect(try await harness.ref("Go") == ref)
        #expect(try await press(ref) == nil)
        #expect(app.pressed == [10])
    }

    @Test func typingIntoAFieldOfARowKeepsItsReference() async throws {
        addRow(10, "Alice")
        app.add(15, "AXTextField", label: "Note", value: .text(""), to: 13) { $0.settable = [.value] }
        let ref = try await harness.ref("Note")
        #expect(try await harness.perform(.typeText("a", into: .element(ref))).isVerified)
        #expect(try await harness.perform(.typeText("b", into: .element(ref))).isVerified)
        #expect(try await harness.ref("Note") == ref)
    }
}
