import CoreGraphics
import Foundation
import SeatCore
import Testing
@testable import AXDriver
@testable import SystemKit

/// The permit says that the texts must be the ones of the rating: after an approval, and for a word that saves.
@Suite struct UnchangedTests {
    enum Way: CaseIterable { case press, select, insertAtCaret, setText, scroll, makeMain }
    enum Moment: CaseIterable { case beforeTheAction, duringTheLastLook }

    /// "Draft" stands beside the target. "Alice" is directly in the window, where only this rule looks. With a scroll
    /// area in the window its title counts instead.
    private func setUp(_ way: Way) async throws -> (harness: Harness, intent: Intent) {
        let app = FakeApp()
        let harness = Harness(app: app, calls: app, windows: app, makesWindowMain: way == .makeMain)
        app.add(41, "AXStaticText", value: .text("Alice"))
        app.add(9, "AXGroup")
        app.add(11, "AXStaticText", value: .text("Draft"), to: 9)
        func rated(_ name: String) async throws -> Target {
            let ref = try await harness.ref(name)
            #expect(try await harness.signals(ref).surroundings.texts == ["Draft"])
            return .element(ref)
        }
        switch way {
        case .press, .makeMain:
            app.addButton(10, "Save", to: 9)
            if way == .makeMain {
                app.change { state in
                    (state.focused, state.main) = (FakeApp.humanWindow, FakeApp.humanWindow)
                    state.onSet = { id, _, _, state in (state.focused, state.main) = (id, id) }
                }
            }
            return (harness, .click(try await rated("Save")))
        case .select:
            app.add(10, "AXImage", label: "Photo", to: 9) { $0.settable = [.selected] }
            return (harness, .click(try await rated("Photo")))
        case .insertAtCaret, .setText:
            app.add(10, "AXTextArea", label: "Note", value: .text("abc"), to: 9) { field in
                field.selection = way == .insertAtCaret ? NSRange(location: 1, length: 0) : nil
                field.settable = way == .insertAtCaret ? [.value, .selectedText] : [.value]
            }
            return (harness, .typeText("X", into: try await rated("Note")))
        case .scroll:
            app.add(30, "AXScrollArea", to: 9) { area in
                area.attributes.frame = CGRect(x: 500, y: 30, width: 200, height: 100)
                area.links = [.verticalScrollBar: 32]
            }
            app.add(31, "AXTextArea", label: "Page", to: 30) { $0.attributes.frame = CGRect(x: 500, y: 30, width: 200, height: 1100) }
            app.add(32, "AXScrollBar", value: .number(0), to: 30) { $0.settable = [.value] }
            return (harness, .scroll(try await rated("Page"), dx: 0, dy: 100))
        }
    }

    /// Without the word of the permit the same action goes out, so the test looks at the right place.
    @Test(arguments: Way.allCases, [(Moment.beforeTheAction, true), (.duringTheLastLook, true), (.beforeTheAction, false), (.duringTheLastLook, false)])
    func anotherTextAnywhereInTheWindowEndsEveryWayToAct(way: Way, when: (moment: Moment, mustBeUnchanged: Bool)) async throws {
        let (harness, intent) = try await setUp(way), app = harness.app
        let change: @Sendable () -> Void = {
            app.change { state in
                if way == .scroll { state.change(FakeApp.root) { $0.attributes.label = "Bob" } } else { state.change(41) { $0.value = .text("Bob") } }
            }
        }
        if when.moment == .beforeTheAction { change() } else { harness.validity.during(1, change) }
        let error = try await harness.perform(intent, mustBeUnchanged: when.mustBeUnchanged).error
        #expect(error == (when.mustBeUnchanged ? .notDispatched(.surroundingsChanged) : nil))
        // Making the window the main one comes before the last look.
        #expect((app.pressed + app.sets.filter { $0 != FakeApp.root }).isEmpty == when.mustBeUnchanged)
    }

    @Test(arguments: Way.allCases) func aTextThatChangesByItselfEndsNothing(way: Way) async throws {
        let (harness, _) = try await setUp(way), app = harness.app
        app.change { state in state.change(41) { $0.value = .text("5 min ago") } }
        let name = [Way.select: "Photo", .insertAtCaret: "Note", .setText: "Note", .scroll: "Page"][way] ?? "Save"
        let target = Target.element(try await harness.ref(name))
        _ = try await harness.signals(for: target)
        harness.validity.during(1) { app.change { state in state.change(41) { $0.value = .text("6 min ago") } } }
        let intent: Intent = switch way {
        case .press, .makeMain, .select: .click(target)
        case .insertAtCaret, .setText: .typeText("X", into: target)
        case .scroll: .scroll(target, dx: 0, dy: 100)
        }
        #expect(try await harness.perform(intent, mustBeUnchanged: true).error == nil)
    }

    @Test(arguments: [true, false]) func aTextThatIsNotReadOrWasNeverRatedEndsIt(isRated: Bool) async throws {
        let harness = Harness(), app = harness.app
        app.add(41, "AXStaticText", value: .text("Alice"))
        app.addButton(10, "Save")
        let ref = try await harness.ref("Save")
        if isRated {
            _ = try await harness.signals(ref)
            app.change { state in state.change(41) { $0.attributes.unread = [.label] } }
        }
        #expect(try await harness.perform(.click(.element(ref)), mustBeUnchanged: true).error == .notDispatched(.surroundingsChanged))
        #expect(app.pressed.isEmpty)
    }

    /// The question of a sheet counts and the document behind it does not. In a page a role proves nothing, so
    /// both count. A heading in a part of a split view is not in the prompt, the title or a selected row: given up.
    @Test(arguments: [("AXSheet", "AXWindow", true, false), ("AXGroup", "AXSplitGroup", false, false),
                      ("AXSheet", "AXWebArea", true, true)] as [(String, String, Bool, Bool)])
    func whatIsOutsideOfTheSectionDoesNotCount(section: String, parent: String, insideCounts: Bool, outsideCounts: Bool) async throws {
        for changed in [Int32(41), 21] {
            let harness = Harness(), app = harness.app
            app.add(8, parent == "AXWindow" ? "AXGroup" : parent)
            app.add(40, "AXScrollArea", to: 8)
            app.add(41, "AXStaticText", value: .text("Alice"), to: 40)
            app.add(9, section, to: 8)
            app.add(21, "AXStaticText", value: .text("Delete it?"), to: 9)
            app.add(12, "AXScrollArea", to: 9)
            app.add(11, "AXStaticText", value: .text("Draft"), to: 12)
            app.addButton(10, "Delete", to: 12)
            let ref = try await harness.ref("Delete"), before = try await harness.signals(ref)
            app.change { state in state.change(changed) { $0.value = .text("Bob") } }
            let counts = changed == 21 ? insideCounts : outsideCounts
            let result = try await harness.perform(.click(.element(ref)), mustBeUnchanged: true)
            #expect(result.error == (counts ? .notDispatched(.surroundingsChanged) : nil))
            // The engine compares these after the prompt, which shows only the nearest.
            let after = try await harness.signals(ref)
            #expect(after.surroundings.texts == before.surroundings.texts)
            #expect(after.surroundings.stillShows(before.surroundings) == !counts)
        }
    }

    @Test func everyTextOfAnItemCounts() async throws {
        let harness = Harness(), app = harness.app
        app.add(8, "AXTable")
        for row in [Int32(100), 200] {
            app.add(row, "AXRow", to: 8)
            for column in Int32(1)...6 { app.add(row + column, "AXStaticText", value: .text("Cell \(row + column)"), to: row) }
            app.addButton(row + 10, "Delete", to: row)
        }
        _ = try await harness.observe()
        let ref = try #require(harness.driver.references.reference(to: FakeApp.element(110), in: FakeApp.leased))
        _ = try await harness.signals(ref)
        app.change { state in state.change(202) { $0.value = .text("Other row") } }
        app.change { state in state.change(102) { $0.value = .text("Bob") } }
        #expect(try await harness.perform(.click(.element(ref)), mustBeUnchanged: true).error == .notDispatched(.surroundingsChanged))
        #expect(app.pressed.isEmpty)
    }
}
