import AppKit
import Testing
@testable import OverlayUI

/// The panel is never shown here.
@MainActor
struct PromptPanelTests {
    private let names = SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"]))
    private let app = PromptSubject.newApp(Fixture.app(.team(identifier: "com.example.tool", team: "ABCDE12345"), path: "/tmp/tool"))

    private func panel(on display: Display = Fixture.display) -> PromptPanel {
        PromptPanel(
            names: names, displays: { [display] }, activeDisplay: { nil }, present: { _ in }, announce: { _ in },
            voiceOver: VoiceOverWatch(isOn: false)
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

    /// The person can drag it anywhere but at a button.
    @Test func everythingButTheButtonsMovesThePrompt() throws {
        let panel = panel()
        #expect(panel.panel.isMovable && panel.panel.isMovableByWindowBackground)
        for subject in [PromptSubject.action(Fixture.request), app] {
            panel.show(subject, id: 1)
            let view = try #require(panel.panel.contentView)
            for child in [view] + all(view) where !(child is NSButton) && !(child.superview is NSControl) {
                let point = child.convert(CGPoint(x: child.bounds.midX, y: child.bounds.midY), to: view)
                guard let hit = view.hitTest(view.convert(point, to: view.superview)), !(hit is NSButton) else { continue }
                #expect(hit.mouseDownCanMoveWindow, "\(type(of: hit))")
            }
            for button in try buttons(panel) { #expect(!button.mouseDownCanMoveWindow) }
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

    @Test func symbolsGrowWithTheText() {
        let heights = [CGFloat(1), 1.3].map { scale in
            let content = PromptContent(.action(Fixture.request), names: names, styles: TextStyles(scale: scale))
            return all(PromptView(content, onDown: { _, _ in }, onUp: { _, _ in })).compactMap { ($0 as? NSImageView)?.image?.size.height }
        }
        #expect(heights[0].count == 3 && zip(heights[0], heights[1]).allSatisfy { $0 < $1 })
    }

    @Test func aDisplayWithoutRoomGetsASmallerPrompt() throws {
        let low = Display(id: 4, frame: CGRect(x: 0, y: 0, width: 800, height: 360), visibleFrame: CGRect(x: 0, y: 30, width: 800, height: 320))
        let panel = panel(on: low)
        for subject in [PromptSubject.action(Fixture.request), app] {
            panel.show(subject, id: 1)
            let frame = Displays.flip(panel.panel.frame, primaryHeight: low.frame.height)
            #expect(low.promptArea.insetBy(dx: -1, dy: -1).contains(frame), "\(frame)")
        }
    }
}
