import CoreGraphics
import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Testing
@testable import AXDriver
@testable import SystemKit

/// What changes between the first look at the window and the call into the app.
@Suite struct LastLookTests {
    let harness = Harness()
    var app: FakeApp { harness.app }

    private func click(_ ref: ElementRef, expecting text: String? = nil) -> Intent {
        .click(.element(ref), expect: text.flatMap { Condition(.textPresent, text: $0) })
    }

    private func addLamp() {
        app.addButton(10, "Light")
        app.add(20, "AXStaticText", value: .text("off"))
    }

    /// The person enters the window while the target is read for the last time.
    private func personArrivesDuringTheLastLook(atEvent event: Int = 1) {
        harness.validity.during(event) { [app] in app.beforeNext(.attributes) { $0.personEnters() } }
    }

    @Test func aPersonWhoArrivesDuringTheLastLookPreventsAPress() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        personArrivesDuringTheLastLook()
        _ = try await harness.perform(click(ref))
        #expect(app.pressed.isEmpty)
    }

    @Test(arguments: [true, false])
    func aPersonWhoArrivesDuringTheLastLookPreventsAnInsertion(hasCaret: Bool) async throws {
        app.addField(10, "abc", caret: hasCaret ? NSRange(location: 1, length: 0) : nil)
        let ref = try await harness.ref("AXTextArea")
        personArrivesDuringTheLastLook()
        _ = try await harness.perform(.typeText("X", into: .element(ref)))
        #expect(app.sets.isEmpty)
    }

    @Test func aPersonWhoArrivesDuringTheLastLookPreventsASelection() async throws {
        app.add(10, "AXRow", label: "Inbox") { $0.settable = [.selected] }
        let ref = try await harness.ref("Inbox")
        personArrivesDuringTheLastLook()
        _ = try await harness.perform(click(ref))
        #expect(app.sets.isEmpty)
    }

    @Test(arguments: [1, 2])
    func aPersonWhoArrivesDuringTheLastLookPreventsThatScroll(step: Int) async throws {
        app.add(30, "AXScrollArea") { area in
            area.attributes.frame = CGRect(x: 500, y: 30, width: 200, height: 100)
            area.links = [.verticalScrollBar: 32, .horizontalScrollBar: 33]
        }
        app.add(31, "AXTextArea", label: "Page", to: 30) {
            $0.attributes.frame = CGRect(x: 500, y: 30, width: 600, height: 1100)
        }
        for bar in Int32(32)...33 { app.add(bar, "AXScrollBar", value: .number(0), to: 30) { $0.settable = [.value] } }
        let ref = try await harness.ref("Page")
        personArrivesDuringTheLastLook(atEvent: step)
        _ = try await harness.perform(.scroll(.element(ref), dx: 100, dy: 100))
        #expect(app.sets == (step == 1 ? [] : [32]))
    }

    @Test func aPersonInASheetOfASheetIsInTheWindow() async throws {
        addLamp()
        app.add(40, "AXSheet")
        app.add(41, "AXSheet", to: 40)
        let ref = try await harness.ref("Light")
        app.change { ($0.isFrontmost, $0.focused) = (true, 41) }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.humanPresent))
        #expect(app.pressed.isEmpty)
    }

    @Test func anElementReplacedDuringTheFirstLookIsStaleWithoutAnEvent() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        app.beforeNext(.attributes) { $0.replace(10, with: 11) }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.staleElement))
        #expect(harness.validity.events == 0)
        #expect(app.pressed.isEmpty)
    }

    // MARK: - What was so before proves nothing

    @Test func aTargetThatChangedByItselfBeforeThePressProvesNothing() async throws {
        app.add(10, "AXCheckBox", label: "Wrap", value: .number(0)) { $0.canPress = true }
        let ref = try await harness.ref("Wrap")
        harness.validity.during(1) { [app] in app.change { state in state.change(10) { $0.value = .number(1) } } }
        #expect(try await harness.perform(click(ref)).isUnverified)
        #expect(app.pressed == [10])
    }

    @Test func aConditionThatCameTrueBeforeThePressProvesNothing() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        harness.validity.during(1) { [app] in app.change { state in state.change(20) { $0.value = .text("on") } } }
        #expect(try await harness.perform(click(ref, expecting: "on")).isUnverified)
        #expect(app.pressed == [10])
    }

    @Test func aConditionThatCameTrueDuringTheFirstLookProvesNothing() async throws {
        addLamp()
        let ref = try await harness.ref("Light")
        app.beforeNext(.observe) { state in
            // The window and its two elements are read once before.
            state.before[.attributes] = { $0.before[.attributes] = { $0.before[.attributes] = { $0.before[.attributes] = {
                $0.change(20) { $0.value = .text("on") }
            } } } }
        }
        #expect(try await harness.perform(click(ref, expecting: "on")).isUnverified)
        #expect(app.pressed == [10])
    }

    // MARK: - What tells the item

    /// The content beside a sidebar shows another contact. Nobody was told a text, so only the pane shows it.
    @Test func anotherTextInThePaneIsNoticedInTheLastLook() async throws {
        app.add(5, "AXGroup")
        app.add(6, "AXStaticText", value: .text("Folders"), to: 5)
        app.add(9, "AXGroup")
        app.add(11, "AXStaticText", value: .text("Alice"), to: 9)
        app.addButton(10, "Delete", to: 9)
        let ref = try await harness.ref("Delete")
        harness.validity.during(1) { [app] in app.change { state in state.change(11) { $0.value = .text("Bob") } } }
        #expect(try await harness.perform(click(ref)).error == .notDispatched(.staleElement))
        #expect(app.pressed.isEmpty)
    }

    /// Three rows show the same. The first one becomes another item right before the last read of the others.
    @Test func theItemIsReadAfterItsTwins() async throws {
        func lastLook(changingBefore index: Int) async throws -> (pressed: [Int32], read: [Int32]) {
            let app = FakeApp(), calls = SteppedCalls(app)
            let harness = Harness(app: app, calls: calls, windows: calls)
            app.add(9, "AXTable")
            for id in [Int32(10), 20, 30] {
                app.add(id, "AXRow", to: 9)
                app.add(id + 1, "AXStaticText", value: .text("Alice"), to: id)
                app.addButton(id + 2, "Delete", to: id)
            }
            _ = try await harness.observe()
            let ref = try #require(harness.driver.references.reference(to: FakeApp.element(12), in: FakeApp.leased))
            harness.validity.during(1) { calls.arm(before: index) { app.change { state in state.change(11) { $0.value = .text("Bob") } } } }
            _ = try await harness.perform(click(ref))
            return (app.pressed, calls.read)
        }
        let unchanged = try await lastLook(changingBefore: .max)
        #expect(unchanged.pressed == [12])
        let last = try #require(unchanged.read.lastIndex { (20...32).contains(abs($0)) })
        #expect(try await lastLook(changingBefore: last).pressed.isEmpty)
    }
}
