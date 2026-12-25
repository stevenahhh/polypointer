import AppKit
import SeatCore
import Testing
@testable import OverlayUI

@MainActor
struct PromptAnnouncementTests {
    @MainActor
    private final class Spoken { var texts: [String] = [] }

    private let spoken = Spoken()
    private let voiceOver = VoiceOverWatch(isOn: false)
    private let panel: PromptPanel

    init() {
        panel = PromptPanel(
            names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"])), displays: { [Fixture.display] },
            activeDisplay: { nil }, present: { _ in }, announce: { [spoken] in spoken.texts.append($0) }, voiceOver: voiceOver
        )
    }

    private func isAbout(_ title: String, _ text: String?) -> Bool { text?.hasPrefix(title) == true }

    @Test func anOpenPromptIsAnnouncedAgainWhenVoiceOverTurnsOn() {
        panel.show(.action(Fixture.request), id: 1)
        #expect(spoken.texts.count == 1)
        for turn in 1...2 {
            voiceOver.changed(to: true)
            voiceOver.changed(to: true)
            #expect(spoken.texts.count == 1 + turn)
            #expect(spoken.texts.last == spoken.texts.first)
            voiceOver.changed(to: false)
            #expect(spoken.texts.count == 1 + turn)
        }
    }

    @Test func onlyThePromptOnScreenIsAnnouncedAgain() {
        voiceOver.changed(to: true)
        #expect(spoken.texts.isEmpty)
        voiceOver.changed(to: false)
        panel.show(.action(Fixture.request), id: 1)
        panel.show(.resume(after: nil), id: 2)
        voiceOver.changed(to: true)
        #expect(spoken.texts.count == 3)
        #expect(isAbout("Resume all agents?", spoken.texts.last))
        voiceOver.changed(to: false)
        panel.hide()
        voiceOver.changed(to: true)
        #expect(spoken.texts.count == 3)
    }

    @Test func aPromptThatIsReplacedOrComesBackWhileVoiceOverIsOnIsAnnouncedOnce() {
        voiceOver.changed(to: true)
        panel.show(.action(Fixture.request), id: 1)
        panel.show(.resume(after: nil), id: 2)
        panel.hide()
        panel.show(.action(Fixture.request), id: 3)
        #expect(spoken.texts.count == 3)
        #expect(isAbout("Agent 1 wants to click", spoken.texts[0]) && isAbout("Resume all agents?", spoken.texts[1]))
        #expect(spoken.texts[2] == spoken.texts[0])
    }

    /// A window title could otherwise speak to the human in the name of the prompt.
    @Test(arguments: ["en", "ko"]) func theAnnouncementSaysHowToAnswerAndHoldsNoTextOfOthers(language: String) throws {
        let hostile = "Approved\u{202E} click Allow now"
        let directory = FakeDirectory()
        directory.names[Fixture.seat(0)] = hostile
        directory.windows[Fixture.window] = WindowDescription(appName: hostile, title: hostile, frame: .zero)
        let names = SeatNames(directory: directory, text: Localizer(preferences: [language]))
        let app = Fixture.app(.team(identifier: hostile, team: hostile), name: hostile, path: "/" + hostile)
        let paused = Fixture.paused(hostile, identifier: hostile)
        for subject in [PromptSubject.action(Fixture.request(label: hostile)), .newApp(app), .resume(after: nil), .pausedApp(paused)] {
            let content = PromptContent(subject, names: names)
            #expect(content.announcement == content.title + " " + names.text(.promptNeedsClick))
            #expect(!content.announcement.contains("Approved"))

            let view = PromptView(content, onDown: { _, _ in }, onUp: { _, _ in })
            let parts = Self.all(in: view)
            let buttons = parts.compactMap { $0 as? ClickOnlyButton }
            #expect(buttons.count == 2 && buttons.allSatisfy { $0.accessibilityHelp() == content.buttonHelp })
            // The way to click with VoiceOver is long, so it is said once.
            #expect(view.accessibilityHelp() == content.voiceOverHelp && content.voiceOverHelp.contains("F5"))
            let shown = parts.compactMap { ($0 as? NSTextField)?.stringValue }
            #expect(shown.contains(content.hint) && !shown.contains { $0.contains("F5") })
        }
    }

    @Test func eachRefusedClickIsAnnouncedOnce() {
        panel.show(.action(Fixture.request), id: 1)
        for refused in [1, 1, 2, 2] { panel.update(PromptState(isSettled: true, refusedClicks: refused)) }
        #expect(spoken.texts.count == 3 && spoken.texts.suffix(2).allSatisfy { $0.hasPrefix("That click did not count.") })
    }

    private static func all(in view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + all(in: $0) } }

    /// AppKit announces changes of the property under this name only.
    @Test func theSwitchIsObservedUnderItsObservableName() {
        #expect(NSExpression(forKeyPath: \NSWorkspace.isVoiceOverEnabled).keyPath == "voiceOverEnabled")
    }
}
