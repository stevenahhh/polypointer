import SeatCore
import Testing
@testable import OverlayUI

@MainActor @Suite struct PromptReasonsTests {
    @Test(arguments: ["en", "ko"])
    func promptSaysWhyItAsksAndWhatHasNoName(language: String) {
        let text = Localizer(preferences: [language])
        func reasons(
            _ reason: ConfirmationReason, intent: IntentKind = .click, label: String? = "Open", names: [String] = [], isUnnamed: Bool = false
        ) -> [String] {
            let request = ConfirmationRequest(
                seat: Fixture.seat(0), window: Fixture.window, intent: intent, reason: reason, label: label, names: names, surroundings: .none,
                isUnnamed: isUnnamed
            )
            let content = PromptContent(.action(request), names: SeatNames(directory: FakeDirectory(), text: text))
            // Above the box, and never among the small grey lines.
            #expect(content.gaps == [text(.nearbyNone)])
            return content.reasons.map(\.text)
        }
        #expect(reasons(.risk(.unclassified)) == [text(.promptUnclassified)])
        #expect(reasons(.risk(.risky)) == [text(.promptRisky)])
        for label in [nil, " "] as [String?] {
            #expect(reasons(.risk(.unclassified), label: label) == [text(.promptUnclassified), text(.targetUnnamed)])
            #expect(reasons(.risk(.risky), label: label) == [text(.promptRisky), text(.targetUnnamed)])
        }
        // The label is the key then, and not a name that could be wrong.
        #expect(reasons(.risk(.unclassified), intent: .pressKey, label: "Return", isUnnamed: true) == [text(.promptUnclassified)])
        #expect(reasons(.risk(.risky), names: ["Open", " ", "Send"]) == [text(.promptRisky), text(.targetOneUnnamed)])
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
