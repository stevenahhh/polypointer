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

    /// A row that an approval is for, with a part whose name is not answered. What the row shows is what the approval is about: another
    /// number or another person ends it, before the action and in the last look, as it does when every name is answered.
    struct Row: Sendable, CustomStringConvertible {
        let button: String, before: String, after: String, part: String, isTicked: Bool, isLate: Bool

        var description: String { "\(button) \(isTicked ? "ticked" : "selected") row, not answered: \(part); \(before) then \(after); \(isLate ? "late" : "early")" }

        static let all: [Row] = [("Send", "Alice", "Bob"), ("Delete", "Alice", "Bob"), ("Delete", "1041", "1043")].flatMap { change in
            [false, true].flatMap { isTicked in
                ["nothing", "the row", "a picture before the text", "a picture after the text"].flatMap { part in
                    [false, true].map { Row(button: change.0, before: change.1, after: change.2, part: part, isTicked: isTicked, isLate: $0) }
                }
            }
        }
    }

    @Test(arguments: Row.all)
    func aRowThatShowsAnotherTextIsNotPressedWhateverPartOfItIsNotAnswered(row: Row) async throws {
        let harness = Harness(), app = harness.app
        app.add(60, "AXTable"); app.add(61, "AXToolbar"); app.addButton(10, row.button, to: 61)
        app.add(70, "AXRow", to: 60) {
            $0.attributes.isSelected = row.isTicked ? nil : true
            if row.part == "the row" { $0.answers = FakeApp.textView }
        }
        if row.part == "a picture before the text" { app.add(71, "AXImage", to: 70) { $0.answers = FakeApp.textView } }
        app.add(72, "AXStaticText", value: .text(row.before), to: 70)
        if row.part == "a picture after the text" { app.add(73, "AXImage", to: 70) { $0.answers = FakeApp.textView } }
        if row.isTicked { app.add(74, "AXCheckBox", value: .number(1), to: 70) }
        _ = try await harness.observe()
        let ref = try #require(harness.driver.references.reference(to: FakeApp.element(10), in: FakeApp.leased))
        _ = try await harness.signals(ref)
        let change: @Sendable () -> Void = { app.change { $0.change(72) { $0.value = .text(row.after) } } }
        if row.isLate { harness.validity.during(1, change) } else { change() }
        _ = try await harness.perform(.click(.element(ref)), mustBeUnchanged: true)
        #expect(app.pressed.isEmpty, "\(row)")
    }
}
