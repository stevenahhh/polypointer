import ApplicationServices
import SeatCore
import Testing
@testable import AXDriver

/// What the prompt does not show is counted once for each element, and never fewer than it is for the same window whose elements have no
/// name at all.
@Suite struct NotShownCountTests {
    private func counts(_ answers: [String: AXError], text: String?) async throws -> (shown: Int, withValues: Int) {
        let harness = Harness(), app = harness.app
        app.add(50, "AXSplitGroup"); app.add(51, "AXScrollArea", to: 50); app.add(52, "AXScrollArea", to: 50); app.add(53, "AXGroup", to: 52)
        for i in Int32(0)..<5 { app.add(60 + i, "AXStaticText", value: .text("Account \(i)"), to: 51) }
        app.addButton(10, "Delete", to: 53)
        app.add(30, "AXTextArea", value: text.map { .text($0) }, to: 53) { $0.answers = answers }
        let found = try await harness.signals(harness.ref("Delete"))
        return (found.surroundings.leftOut, found.surroundingsWithValues.leftOut)
    }

    @Test(arguments: [nil, "notes"] as [String?])
    func anUnansweredViewIsNeverCountedLessThanANamelessOne(text: String?) async throws {
        let nameless = try await counts([:], text: text), unanswered = try await counts(FakeApp.textView, text: text)
        #expect(unanswered.shown >= nameless.shown && unanswered.withValues >= nameless.withValues, "\(nameless) \(unanswered)")
    }

    @Test func anEmptyViewIsCountedOnceMoreThanTheTextsThatAreNotShown() async throws {
        let nameless = try await counts([:], text: nil), unanswered = try await counts(FakeApp.textView, text: nil)
        #expect(unanswered.shown == nameless.shown + 1 && unanswered.withValues == nameless.withValues + 1, "\(nameless) \(unanswered)")
    }

    @Test func aViewWithATextIsCountedOnceAndNotTwice() async throws {
        let nameless = try await counts([:], text: "notes"), unanswered = try await counts(FakeApp.textView, text: "notes")
        #expect(unanswered.shown == nameless.shown && unanswered.withValues == nameless.withValues, "\(nameless) \(unanswered)")
    }
}
