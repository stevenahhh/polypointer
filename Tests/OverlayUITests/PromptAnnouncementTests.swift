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
        panel.show(.resume, id: 2)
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
        panel.show(.resume, id: 2)
        panel.hide()
        panel.show(.action(Fixture.request), id: 3)
        #expect(spoken.texts.count == 3)
        #expect(isAbout("Allow this action?", spoken.texts[0]) && isAbout("Resume all agents?", spoken.texts[1]))
        #expect(spoken.texts[2] == spoken.texts[0])
    }

    /// AppKit announces changes of the property under this name only.
    @Test func theSwitchIsObservedUnderItsObservableName() {
        #expect(NSExpression(forKeyPath: \NSWorkspace.isVoiceOverEnabled).keyPath == "voiceOverEnabled")
    }
}
