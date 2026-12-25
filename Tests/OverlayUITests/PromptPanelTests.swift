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

    /// What is under the pointer is new then, also when the press began before.
    @Test func aClickRightAfterThePromptMovedDoesNotCount() async throws {
        let panel = panel(), hardware = FakeHardware()
        let center = PromptCenter(
            clock: FakeClock(), timeout: .seconds(60), engineTimeout: .seconds(60), policy: hardware.policy, surface: panel
        )
        panel.center = center
        #expect(panel.panel.delegate === panel)
        let answer = Task { await center.answer(.action(Fixture.request)) }
        try await within { while await center.openRequests == 0 { await Task.yield() } }
        func down() { center.mouseDown(.approve, prompt: 1, input: hardware.click()) }
        func up() { center.mouseUp(.approve, prompt: 1, input: hardware.click()) }
        hardware.pass(1)
        down()
        panel.windowDidMove(Notification(name: NSWindow.didMoveNotification))
        up()
        #expect(center.openRequests == 1)
        down()
        up()
        #expect(center.openRequests == 1)
        hardware.pass(1)
        down()
        up()
        #expect(try await within { await answer.value } == .approved)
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

    @Test func theDetailsStayOnTheDisplayWhereverThePromptWasDragged() throws {
        let panel = panel()
        panel.show(app, id: 1)
        panel.panel.setFrameOrigin(CGPoint(x: Fixture.display.frame.minX + 4, y: panel.panel.frame.minY))
        let top = panel.panel.frame.maxY
        try #require(panel.panel.contentView as? PromptView).toggleDetails()
        #expect(panel.panel.frame.minX == Fixture.display.visibleFrame.minX && panel.panel.frame.maxY == top)
    }

    @Test func theDisclosureShowsWhetherTheDetailsAreOpen() throws {
        let panel = panel()
        panel.show(app, id: 1)
        let view = try #require(panel.panel.contentView), width = panel.panel.frame.width
        let triangle = try #require(all(view).compactMap { $0 as? NSButton }.first { $0.bezelStyle == .disclosure })
        let words = try #require(all(view).compactMap { $0 as? NSButton }.first { $0.title == "More about allowing" })
        #expect(triangle.state == .off)
        for (button, isOpen) in [(triangle, true), (words, false), (words, true), (triangle, false)] {
            button.performClick(nil)
            #expect(triangle.state == (isOpen ? .on : .off) && (panel.panel.frame.width > width) == isOpen)
        }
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
