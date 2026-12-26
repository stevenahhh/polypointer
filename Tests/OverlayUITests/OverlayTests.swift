import AppKit
import SeatCore
import Testing
@testable import OverlayUI

@MainActor
struct OverlayTests {
    private let harness = OverlayHarness()
    private var overlay: SeatOverlay { harness.overlay }
    private let seat = Fixture.seat(0)

    @Test func cursorsFollowTheEngineAndRestWithoutLinksOrTimers() async throws {
        #expect(overlay.activity == OverlayActivity(displayLinks: 0, timers: 0))
        let marker = try await harness.prompt.ask()
        let waiting = try await harness.prompt.ask()
        // Until the prompt closes, and until a click on it counts.
        #expect(overlay.activity.timers == 2)
        let control = harness.control
        control.emit(.opened(seat))
        control.emit(.leased(seat, Fixture.window))
        control.emit(Fixture.acting(seat, .point(WindowPoint(x: 10, y: 20))))
        control.emit(.stopped(epoch: 1))
        overlay.follow()
        // Events may arrive in several steps. The last one closes the prompts, so all are shown now.
        _ = try await within { await marker.value }
        _ = try await within { await waiting.value }
        harness.cursors.ticker.tick(1)
        harness.cursors.ticker.tick(2)
        #expect(harness.cursors.surface(slot: 0)?.tip == CGPoint(x: 110, y: 120))
        try await harness.timersEnd()
        #expect(overlay.activity == OverlayActivity(displayLinks: 0, timers: 0))
    }

    @Test func closingASeatWhileItsCursorMovesRemovesTheCursor() throws {
        harness.apply(.opened(seat))
        harness.apply(.leased(seat, Fixture.window))
        harness.apply(Fixture.acting(seat, .point(WindowPoint(x: 10, y: 20))))
        #expect(overlay.activity.displayLinks == 1)
        let surface = try #require(harness.cursors.surface(slot: 0))
        harness.apply(.closed(seat))
        harness.apply(.finished(Fixture.receipt(seat, .stopped(.seatClosed, eventsPosted: 1))))
        #expect(surface.isClosed)
        #expect(harness.cursors.surface(slot: 0) == nil)
        #expect(overlay.activity.displayLinks == 0)
        #expect(!harness.overlay.menu.menu.items.contains { $0.identifier == MenuPart.agent })
    }

    @Test func aRenamedSeatShowsItsNewName() {
        harness.apply(.opened(seat))
        harness.apply(.leased(seat, Fixture.window))
        harness.directory.names[seat] = "Writer\u{202E}\n" + String(repeating: "x", count: 100)
        harness.apply(Fixture.acting(seat, .point(WindowPoint(x: 10, y: 20))))
        #expect(harness.cursors.surface(slot: 0)?.style.name == "1 \u{2068}Writer " + String(repeating: "x", count: 17) + "\u{2026}\u{2069}")
        harness.directory.names[seat] = nil
        harness.apply(Fixture.acting(seat, .point(WindowPoint(x: 10, y: 30))))
        #expect(harness.cursors.surface(slot: 0)?.style.name == "Agent 1")
    }

    @Test func aDisplayChangePutsCursorsBackOnTheirWindows() {
        harness.apply(.opened(seat))
        harness.apply(.leased(seat, Fixture.window))
        harness.directory.windows[Fixture.window] = WindowDescription(
            appName: "Editor", title: "Notes", frame: CGRect(x: 0, y: 0, width: 200, height: 100)
        )
        overlay.displaysChanged()
        #expect(harness.cursors.surface(slot: 0)?.tip == CGPoint(x: 188, y: 12))
    }

    @Test func aCursorShowsWhatItsAgentDoes() async throws {
        func state() -> CursorStyle.State? { harness.cursors.surface(slot: 0)?.style.state }
        harness.apply(.opened(seat))
        harness.apply(.leased(seat, Fixture.window))
        #expect(state() == .idle)
        harness.apply(Fixture.acting(seat, nil))
        #expect(state() == .acting)
        let request = try await harness.prompt.ask()
        #expect(state() == .waiting)
        harness.prompt.settle()
        harness.prompt.click(.approve)
        #expect(state() == .acting)
        harness.apply(.stopped(epoch: 1))
        #expect(state() == .stopped)
        harness.apply(.resumed)
        #expect(state() == .acting)
        _ = try await within { await request.value }
    }

    @Test func aCursorStandsOnlyWhereItsWindowIsSeen() throws {
        let place = CGRect(x: 100, y: 100, width: 400, height: 300)
        let own = WindowStack.Entry(window: Fixture.window, frame: place)
        func other(_ frame: CGRect) -> WindowStack.Entry { WindowStack.Entry(window: Fixture.otherWindow, frame: frame) }
        harness.apply(.opened(seat))
        harness.apply(.leased(seat, Fixture.window))
        harness.apply(Fixture.acting(seat, .point(WindowPoint(x: 10, y: 20))))
        let covering = CGRect(x: 0, y: 0, width: 150, height: 150), beside = CGRect(x: 300, y: 100, width: 900, height: 300)
        let cases: [(entries: [WindowStack.Entry], isSeen: Bool)] = [
            ([own], true), ([other(covering), own], false), ([own, other(covering)], true), ([other(beside), own], true), ([other(beside)], false),
            ([], false),
        ]
        for (entries, isSeen) in cases {
            harness.directory.stack = WindowStack(entries)
            overlay.windowsChanged()
            #expect((harness.cursors.surface(slot: 0)?.tip != nil) == isSeen, "\(entries)")
            #expect(harness.titles.contains("Agent 1"))
        }
        harness.directory.stack = .unknown
        overlay.windowsChanged()
        #expect(harness.cursors.surface(slot: 0)?.tip == CGPoint(x: 110, y: 120))
    }

    @Test func shuttingDownDeniesPromptsAndRemovesCursors() async throws {
        harness.apply(.opened(seat))
        harness.apply(.leased(seat, Fixture.window))
        let surface = try #require(harness.cursors.surface(slot: 0))
        let task = try await harness.prompt.ask()
        overlay.shutDown()
        #expect(try await within { await task.value } == .unanswered)
        #expect(surface.isClosed)
        #expect(try await within { await overlay.prompts.ask(Fixture.request) } == .denied)
        #expect(harness.prompt.surface.history.count == 1)
        harness.apply(.leased(seat, Fixture.otherWindow))
        #expect(harness.cursors.surfaces.count == 1)
        try await harness.timersEnd()
        #expect(overlay.activity == OverlayActivity(displayLinks: 0, timers: 0))
    }

    @Test func openingTheMenuAndAConfirmationRequestAskTheEngine() async throws {
        overlay.follow()
        let asked = harness.control.asked
        try await asked.wait()
        let menu = try #require(overlay.menu.menu.items[0].menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        try await asked.wait(for: 2)
        let request = try await harness.prompt.ask()
        try await asked.wait(for: 3)
        overlay.refresh()
        try await asked.wait(for: 4)
        overlay.prompts.cancelAll()
        _ = try await within { await request.value }
    }

    @Test func aStopThatChangesNothingStillAsksTheEngine() async throws {
        overlay.follow()
        try await harness.control.asked.wait()
        let before = harness.control.asked.count
        try await within { await overlay.stopAll().value }
        try await harness.control.asked.wait(for: before + 1)
    }

    @Test func aDisplayChangeMovesThePromptAndRestartsItsSettleTime() async throws {
        let cursors = harness.cursors
        let hardware = FakeHardware()
        let shown = Counter()
        let names = SeatNames(directory: harness.directory, text: Localizer(preferences: ["en"]))
        let panel = PromptPanel(names: names, displays: { cursors.displays }, activeDisplay: { cursors.displays.last?.id }, present: { _ in shown.add() }, announce: { _ in })
        let center = PromptCenter(
            clock: FakeClock(), timeout: .seconds(60), engineTimeout: .seconds(60), policy: hardware.policy, surface: panel
        )
        panel.center = center
        let overlay = SeatOverlay(
            control: harness.control, clock: InstantClock(), names: names, deck: harness.cursors.deck, ticker: harness.cursors.ticker,
            registrar: harness.registrar, prompts: center, promptPanel: panel,
            permissions: PermissionCenter(access: FakePermissionAccess())
        )
        let task = Task { await center.answer(.action(Fixture.request)) }
        try await shown.wait()
        hardware.pass(1)
        let before = panel.panel.frame
        center.mouseDown(.approve, prompt: 1, input: hardware.click())
        cursors.displays = [Fixture.display, Fixture.secondDisplay]
        overlay.displaysChanged()
        #expect(panel.panel.frame.minX - before.minX == Fixture.secondDisplay.frame.width)
        center.mouseUp(.approve, prompt: 1, input: hardware.click())
        center.mouseDown(.approve, prompt: 1, input: hardware.click())
        center.mouseUp(.approve, prompt: 1, input: hardware.click())
        #expect(center.openRequests == 1)
        hardware.pass(0.6)
        center.mouseDown(.approve, prompt: 1, input: hardware.click())
        center.mouseUp(.approve, prompt: 1, input: hardware.click())
        #expect(try await within { await task.value } == .approved)
        #expect(!panel.panel.isVisible)
    }
}
