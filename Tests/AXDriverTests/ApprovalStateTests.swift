import ApplicationServices
import SeatCore
import Testing
@testable import AXDriver

/// An element with no name and one whose name is not answered are not the same for an approval: a flip from one to the other, before the
/// action or in the last look, ends it, in a sheet and in a selected row as everywhere.
@Suite struct ApprovalStateTests {
    enum Place: CaseIterable, CustomStringConvertible {
        case checkBoxInASheet, selectedRow

        var description: String { self == .checkBoxInASheet ? "a check box in a sheet" : "a selected row" }
    }

    private func pressAfter(_ place: Place, from: [String: AXError], to: [String: AXError], isLate: Bool) async throws -> ActionError? {
        let harness = Harness(), app = harness.app
        let parent: Int32 = 61
        if place == .checkBoxInASheet { app.add(60, "AXSheet"); app.add(61, "AXGroup", to: 60) } else { app.add(60, "AXTable"); app.add(61, "AXToolbar") }
        app.addButton(10, "Delete", to: parent)
        app.add(20, "AXStaticText", value: .text("Near"), to: parent)
        let role = place == .checkBoxInASheet ? "AXCheckBox" : "AXRow"
        app.add(30, role, value: place == .checkBoxInASheet ? .number(1) : nil, to: 60) {
            $0.answers = from
            $0.attributes.isSelected = place == .selectedRow ? true : nil
        }
        let ref = try await harness.ref("Delete")
        _ = try await harness.signals(ref)
        let change: @Sendable () -> Void = { app.change { $0.change(30) { $0.answers = to } } }
        if isLate { harness.validity.during(1, change) } else { change() }
        return try await harness.perform(.click(.element(ref)), mustBeUnchanged: true).error
    }

    @Test(arguments: Place.allCases, [false, true])
    func aStateThatDoesNotChangeIsPressed(place: Place, isLate: Bool) async throws {
        #expect(try await pressAfter(place, from: FakeApp.textView, to: FakeApp.textView, isLate: isLate) == nil, "\(place)")
        #expect(try await pressAfter(place, from: [:], to: [:], isLate: isLate) == nil, "\(place)")
    }

    @Test(arguments: Place.allCases, [false, true])
    func aFlipBetweenNoNameAndNotAnsweredEndsTheApproval(place: Place, isLate: Bool) async throws {
        #expect(try await pressAfter(place, from: [:], to: FakeApp.textView, isLate: isLate) != nil, "\(place) no name to not answered")
        #expect(try await pressAfter(place, from: FakeApp.textView, to: [:], isLate: isLate) != nil, "\(place) not answered to no name")
    }
}
