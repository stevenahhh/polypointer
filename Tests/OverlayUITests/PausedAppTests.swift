import AppKit
import Testing
@testable import OverlayUI

/// Agents may not click in an app for now, because something changed for the person while one acted there.
@MainActor
struct PausedAppTests {
    private let harness = OverlayHarness()
    private var overlay: SeatOverlay { harness.overlay }

    /// The places of the rows when the person opens the menu now.
    private func rows() throws -> [Int] {
        let menu = try #require(overlay.menuItems[0].menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        return overlay.menuItems.indices.filter { overlay.menuItems[$0].identifier == MenuPart.pausedApp }
    }

    @Test func theMenuHasARowForEachPausedAppAndOnlyThen() throws {
        #expect(try rows().isEmpty)
        // Without a name that can be read the person still learns which app it is.
        harness.paused = [Fixture.pausedApp, Fixture.paused("\u{200B}", identifier: "com.example.mail")]
        let found = try rows().map { overlay.menuItems[$0] }
        #expect(found.count == 2 && found.allSatisfy { $0.title == "Allow Clicks in an App Again\u{2026}" && $0.isEnabled })
        #expect(zip(found, ["Editor", "com.example.mail"]).allSatisfy { $0.subtitle?.hasPrefix("\u{2068}\($1)\u{2069}. ") == true })
        harness.paused = []
        #expect(try rows().isEmpty)
    }

    /// Any program can press an item of a menu, so the click on the prompt is the answer.
    @Test func onlyAHardwareClickOnThePromptLetsAgentsClickAgain() async throws {
        harness.paused = [Fixture.pausedApp]
        let prompt = harness.prompt
        for (turn, answer) in [(1, PromptChoice.deny), (2, .approve)] {
            harness.press(try #require(try rows().first))
            try await prompt.surface.shown.wait(for: turn)
            #expect(prompt.surface.history.last?.subject == .pausedApp(Fixture.pausedApp))
            prompt.settle()
            prompt.click(.approve, input: prompt.hardware.postedClick())
            #expect(prompt.surface.isVisible && harness.allowed.isEmpty)
            prompt.click(answer)
            #expect(!prompt.surface.isVisible)
            if answer == .deny { try await prompt.pause() }
        }
        try await harness.allowances.wait()
        #expect(harness.allowed == [Fixture.pausedApp])
        #expect(!overlay.menuItems.contains { $0.identifier == MenuPart.pausedApp })
    }

    @Test func rowAndQuestionSayWhyAndNameThePersonWhereItMayHaveBeenThem() throws {
        let names = SeatNames(directory: harness.directory, text: Localizer(preferences: ["en"]))
        var reasons: Set<String> = []
        for change in PausedApp.Change.allCases {
            for mayBePerson in [false, true] {
                let app = Fixture.paused("Editor", change, mayBePerson: mayBePerson), content = PromptContent(.pausedApp(app), names: names)
                let reason = try #require(content.reasons.first?.text)
                harness.paused = [app]
                let row = try #require(try rows().first)
                #expect(overlay.menuItems[row].subtitle == "\u{2068}Editor\u{2069}. \(reason)")
                let namesPerson = reason.contains("You or an agent") || reason.contains("You, an agent or the app")
                #expect(content.reasons.count == 1 && namesPerson == (mayBePerson && change != .notKnown), "\(reason)")
                #expect(content.box?.rows.map(\.label) == ["App"] && content.box?.rows.first?.texts.map(\.shown) == ["\u{201C}\u{2068}Editor\u{2069}\u{201D}"])
                reasons.insert(reason)
            }
        }
        // Whoever cannot tell what changed cannot tell who did it either.
        #expect(reasons.count == 2 * PausedApp.Change.allCases.count - 1)
    }
}
