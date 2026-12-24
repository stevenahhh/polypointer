import SeatCore
import Testing
@testable import OverlayUI

@MainActor @Suite struct PromptNotProvenTests {
    @Test(arguments: ["en", "ko"])
    func promptSaysOnceThatTheTargetIsNotProven(language: String) {
        let text = Localizer(preferences: [language])
        func notes(_ reason: ConfirmationReason, isNotProven: Bool) -> [String] {
            let request = ConfirmationRequest(
                seat: Fixture.seat(0), window: Fixture.window, intent: .click, reason: reason, label: nil, surroundings: .none, isNotProven: isNotProven
            )
            return PromptContent(.action(request), names: SeatNames(directory: FakeDirectory(), text: text)).notes
        }
        #expect(notes(.risk(.unclassified), isNotProven: true) == [text(.promptNotProven)])
        #expect(notes(.risk(.risky), isNotProven: true) == [text(.promptRisky), text(.promptNotProven)])
        #expect(notes(.pointerTakeover, isNotProven: true) == [text(.promptTakeoverNote), text(.promptNotProven)])
        #expect(notes(.risk(.risky), isNotProven: false) == [text(.promptRisky), text(.promptNamesNote)])
    }
}
