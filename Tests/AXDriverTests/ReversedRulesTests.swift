import ApplicationServices
import SeatCore
import Testing
@testable import AXDriver

/// Rules about a name that is not answered which a reversed build did not fail on.
@Suite struct ReversedRulesTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    private func addRow(_ id: Int32, _ name: String) {
        app.add(id, "AXRow")
        app.add(id + 1, "AXCell", to: id)
        app.add(id + 2, "AXStaticText", value: .text(name), to: id + 1)
        app.add(id + 3, "AXCell", to: id)
        app.addButton(id + 4, "Delete", to: id + 3)
    }

    @Test func aNameThatStopsAnsweringInTheLastLookEndsTheAction() async throws {
        addRow(10, "Alice")
        addRow(20, "Carol")
        _ = try await harness.observe()
        let ref = try #require(harness.driver.references.reference(to: FakeApp.element(14), in: FakeApp.leased))
        harness.validity.during(1) { [app] in app.change { $0.change(12) { $0.answers = FakeApp.textView } } }
        #expect(try await harness.perform(.click(.element(ref))).error == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
    }

    @Test(arguments: [[:], FakeApp.textView] as [[String: AXError]])
    func theNameOfTheDefaultButtonIsNotKnownWhileItIsNotAnswered(answers: [String: AXError]) async throws {
        app.add(20, "AXTextField", label: "Name")
        app.add(10, "AXButton") { $0.canPress = true; $0.answers = answers }
        app.add(11, "AXStaticText", value: .text("Search"), to: 10)
        app.change { $0.elements[FakeApp.root]!.links[.defaultButton] = 10 }
        let name = try await harness.ref("Name")
        if answers.isEmpty {
            #expect(try await harness.signals(name).defaultButtonLabel == "Search")
        } else {
            await #expect(throws: AXPerceptionError.notReadable) { try await harness.signals(name) }
        }
    }
}
