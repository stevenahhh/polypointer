import AppKit
import Testing
@testable import OverlayUI

@MainActor
struct PromptButtonTests {
    @Test func onlyMouseEventsReachTheHandlers() throws {
        var downs = 0
        var ups: [Bool] = []
        let button = ClickOnlyButton(title: "Allow", help: "Click", onDown: { _ in downs += 1 }, onUp: { inside, _ in ups.append(inside) })
        button.frame = CGRect(x: 0, y: 0, width: 100, height: 30)
        let returnKey = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        button.performClick(nil)
        button.cell?.performClick(nil)
        _ = button.accessibilityPerformPress()
        #expect(button.action == nil)
        #expect(!button.performKeyEquivalent(with: returnKey))
        #expect(!button.acceptsFirstResponder)
        #expect(button.acceptsFirstMouse(for: nil))
        #expect(button.keyEquivalent.isEmpty)
        #expect(downs == 0 && ups.isEmpty)

        func mouse(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: 10), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        button.mouseDown(with: try mouse(.leftMouseDown, 10))
        button.mouseUp(with: try mouse(.leftMouseUp, 10))
        button.mouseUp(with: try mouse(.leftMouseUp, 500))
        #expect(downs == 1)
        #expect(ups == [true, false])
    }

    /// The screen cases find the prompt and its buttons by these names.
    @Test func thePartsOfAPromptHaveNamesThatFitTheirAnswer() throws {
        let names = SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"]))
        #expect(PromptPanel(names: names).panel.identifier == PromptPart.panel)
        for subject in [PromptSubject.action(Fixture.request), .newApp(Fixture.app(.unproven)), .resume] {
            var pressed: [PromptChoice] = []
            let view = PromptView(PromptContent(subject, names: names), onDown: { choice, _ in pressed.append(choice) }, onUp: { _, _ in })
            view.update(PromptState(isSettled: true))
            for (part, choice) in [(PromptPart.approve, PromptChoice.approve), (PromptPart.deny, .deny)] {
                let found = Self.all(in: view).filter { $0.identifier == part }
                #expect(found.count == 1)
                let event = try #require(NSEvent.mouseEvent(
                    with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                    clickCount: 1, pressure: 1
                ))
                found.first?.mouseDown(with: event)
                #expect(pressed.last == choice)
            }
        }
    }

    private static func all(in view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + all(in: $0) } }

    @Test func overlayPanelsNeverTakeFocusAndStayVisible() {
        let cursor = CursorPanel(style: CursorStyle(slot: 0, name: "Agent 1"), label: "Cursor of Agent 1").panel
        let prompt = PromptPanel(names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"]))).panel
        for panel in [cursor, prompt] {
            #expect(!panel.canBecomeKey)
            #expect(!panel.canBecomeMain)
            #expect(!panel.hidesOnDeactivate)
            #expect(panel.styleMask.contains(.nonactivatingPanel))
            #expect(!panel.isVisible)
        }
        #expect(cursor.ignoresMouseEvents)
        #expect(!prompt.ignoresMouseEvents)
        #expect(prompt.level > cursor.level)
    }
}
