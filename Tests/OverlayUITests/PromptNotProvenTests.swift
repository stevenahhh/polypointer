import SeatCore
import Testing
@testable import OverlayUI

@MainActor @Suite struct PromptNotProvenTests {
    @Test(arguments: ["en", "ko"])
    func promptSaysOnceThatTheTargetIsNotProven(language: String) {
        let text = Localizer(preferences: [language])
        func notes(_ reason: ConfirmationReason, isNotProven: Bool, label: String? = "Open", isUnnamed: Bool = false) -> [String] {
            let request = ConfirmationRequest(
                seat: Fixture.seat(0), window: Fixture.window, intent: .click, reason: reason, label: label, surroundings: .none, isNotProven: isNotProven,
                isUnnamed: isUnnamed
            )
            return PromptContent(.action(request), names: SeatNames(directory: FakeDirectory(), text: text)).notes
        }
        #expect(notes(.risk(.unclassified), isNotProven: true) == [text(.promptNotProven)])
        #expect(notes(.risk(.risky), isNotProven: true) == [text(.promptRisky), text(.promptNotProven)])
        #expect(notes(.pointerTakeover, isNotProven: true) == [text(.promptTakeoverNote), text(.promptNotProven)])
        // A control without a name is not said to have one.
        #expect(notes(.risk(.unclassified), isNotProven: true, label: nil) != notes(.risk(.unclassified), isNotProven: true))
        #expect(notes(.risk(.unclassified), isNotProven: true, label: "Return", isUnnamed: true) == notes(.risk(.unclassified), isNotProven: true, label: nil))
        #expect(notes(.risk(.unclassified), isNotProven: true, label: " ") == notes(.risk(.unclassified), isNotProven: true, label: nil))
        #expect(notes(.risk(.risky), isNotProven: false) == [text(.promptRisky), text(.promptNamesNote)])
    }

    /// The question is about all links of the site, so the site is named and the button does not say "once".
    @Test(arguments: ["en", "ko"])
    func thePromptForLinksNamesTheSite(language: String) {
        let text = Localizer(preferences: [language])
        let request = Fixture.request(label: "World news", reason: .followLinks(site: "https://a.test"))
        let content = PromptContent(.action(request), names: SeatNames(directory: FakeDirectory(), text: text))
        #expect(content.title == text(.promptLinksTitle) && content.approve == text(.promptAllowLinks))
        #expect(content.notes == [text(.promptLinksNote), text(.promptNamesNote)])
        #expect(content.rows.contains { $0.label == text(.fieldSite) && $0.value == "https://a.test" })
    }
}
