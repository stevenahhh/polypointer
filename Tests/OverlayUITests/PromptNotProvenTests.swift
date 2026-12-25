import SeatCore
import Testing
@testable import OverlayUI

@MainActor @Suite struct PromptNotProvenTests {
    @Test(arguments: ["en", "ko"])
    func promptSaysOnceThatTheTargetIsNotProven(language: String) {
        let text = Localizer(preferences: [language])
        func reasons(
            _ reason: ConfirmationReason, isNotProven: Bool, intent: IntentKind = .click, label: String? = "Open", names: [String] = [],
            isUnnamed: Bool = false
        ) -> [String] {
            let request = ConfirmationRequest(
                seat: Fixture.seat(0), window: Fixture.window, intent: intent, reason: reason, label: label, names: names, surroundings: .none,
                isNotProven: isNotProven, isUnnamed: isUnnamed
            )
            let content = PromptContent(.action(request), names: SeatNames(directory: FakeDirectory(), text: text))
            // Above the box, and never among the small grey lines.
            #expect(content.gaps == [text(.nearbyNone)])
            return content.reasons.map(\.text)
        }
        #expect(reasons(.risk(.unclassified), isNotProven: true) == [text(.promptNotProven)])
        #expect(reasons(.risk(.risky), isNotProven: true) == [text(.promptRisky), text(.promptNotProven)])
        #expect(reasons(.pointerTakeover, isNotProven: true) == [text(.promptTakeoverNote), text(.promptNotProven)])
        #expect(reasons(.risk(.risky), isNotProven: false) == [text(.promptRisky)])
        // The first half is why the person is asked at all. Of a control without a name the second would be untrue.
        #expect(text(.promptNotProven).hasPrefix(text(.promptUnclassified)))
        for label in [nil, " "] as [String?] {
            for isNotProven in [true, false] {
                #expect(reasons(.risk(.unclassified), isNotProven: isNotProven, label: label) == [text(.promptUnclassified), text(.targetUnnamed)])
            }
            #expect(reasons(.risk(.risky), isNotProven: true, label: label) == [text(.promptRisky), text(.promptUnclassified), text(.targetUnnamed)])
        }
        // The label is the key then, and not a name that could be wrong.
        #expect(reasons(.risk(.unclassified), isNotProven: true, intent: .pressKey, label: "Return", isUnnamed: true) == [text(.promptUnclassified)])
        #expect(reasons(.risk(.unclassified), isNotProven: true, intent: .pressKey, label: "Return · Open") == [text(.promptNotProven)])
        let several = reasons(.risk(.risky), isNotProven: true, names: ["Open", " ", "Send"])
        #expect(several == [text(.promptRisky), text(.promptNotProven), text(.targetOneUnnamed)])
    }

    /// The first of several is what the prompt calls the target. When it has no name, the box still begins with its row.
    @Test(arguments: ["en", "ko"])
    func aTargetWithoutANameIsSaidSoAndStandsFirstInTheBox(language: String) throws {
        let text = Localizer(preferences: [language])
        let request = ConfirmationRequest(
            seat: Fixture.seat(0), window: Fixture.window, intent: .click, reason: .risk(.risky), label: "Send", names: ["\u{200B}", "Send"],
            surroundings: Surroundings(["Alice"]))
        let content = PromptContent(.action(request), names: SeatNames(directory: FakeDirectory(), text: text))
        #expect(content.reasons.map(\.text) == [text(.promptRisky), text(.targetFirstUnnamed)])
        let rows = try #require(content.box?.rows)
        #expect(rows.map(\.label) == [text(.fieldTarget), text(.fieldAlso), text(.fieldNearbySeveral), text(.fieldApp), text(.fieldWindow)])
        #expect(rows[0].texts.map(\.shown) == [text(.targetNoName)])
        // On the smallest display, with the largest text that still fits.
        let view = PromptView(content, isStrong: false, onDown: { _, _ in }, onUp: { _, _ in })
        #expect(Fixture.smallestDisplay.promptArea.contains(PromptContent.frame(size: view.fittingSize, on: Fixture.smallestDisplay)))
    }
}
