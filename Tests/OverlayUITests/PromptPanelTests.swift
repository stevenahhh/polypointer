import AppKit
import Testing
@testable import OverlayUI

/// The panel is never shown here.
@MainActor
struct PromptPanelTests {
    private let app = PromptSubject.newApp(Fixture.app(.team(identifier: "com.example.tool", team: "ABCDE12345"), path: "/tmp/tool"))

    private func panel() -> PromptPanel {
        PromptPanel(
            names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"])), displays: { [Fixture.display] },
            activeDisplay: { nil }, present: { _ in }, announce: { _ in }, voiceOver: VoiceOverWatch(isOn: false)
        )
    }

    private func all(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + all($0) } }

    private func buttons(_ panel: PromptPanel) throws -> [ClickOnlyButton] {
        all(try #require(panel.panel.contentView)).compactMap { $0 as? ClickOnlyButton }
    }

    @Test func theButtonsOfANewPromptAreNotReady() throws {
        let panel = panel()
        for id in 1...2 {
            panel.show(.action(Fixture.request), id: UInt64(id))
            #expect(try buttons(panel).map(\.isEnabled) == [false, false])
            panel.update(PromptState(isSettled: true))
            #expect(try buttons(panel).map(\.isEnabled) == [true, true])
        }
    }

    @Test func theDetailsMoveNoButton() throws {
        let panel = panel()
        panel.show(app, id: 1)
        func places() throws -> [CGRect] {
            let view = try #require(panel.panel.contentView)
            view.layoutSubtreeIfNeeded()
            return try buttons(panel).map { panel.panel.convertToScreen($0.convert($0.bounds, to: nil)) }
        }
        let before = try places(), width = panel.panel.frame.width
        let view = try #require(panel.panel.contentView as? PromptView)
        view.toggleDetails()
        #expect(panel.panel.frame.width > width)
        #expect(try places() == before)
        view.toggleDetails()
        #expect(panel.panel.frame.width == width)
        #expect(try places() == before)
    }
}
