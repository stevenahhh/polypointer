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
        harness.validity.during(event) { [app] in app.beforeNext(.attributes) { $0.focused = FakeApp.root } }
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

    @Test func aMenuItemIsNotPressedOnceItsWindowLostTheCommandsOfTheApp() async throws {
        app.add(9, "AXMenu")
        app.add(10, "AXMenuItem", label: "Delete", to: 9) { $0.canPress = true }
        harness.focus.move(to: .window(WindowRef(pid: 999, windowID: 1)))
        app.change { state in
            state.isFrontmost = false
            state.focused = FakeApp.root
        }
        let ref = try await harness.ref("Delete")
        harness.validity.during(1) { [app] in
            app.change { state in
                state.isFrontmost = true
                state.focused = FakeApp.humanWindow
            }
        }
        _ = try await harness.perform(click(ref))
        #expect(app.pressed.isEmpty)
    }

    @Test func aPersonInASheetOfASheetIsInTheWindow() async throws {
        addLamp()
        app.add(40, "AXSheet")
        app.add(41, "AXSheet", to: 40)
        let ref = try await harness.ref("Light")
        app.change { $0.focused = 41 }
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
}
