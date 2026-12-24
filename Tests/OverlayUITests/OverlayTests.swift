import AppKit
import SeatCore
import Synchronization
import Testing
@testable import OverlayUI

private struct FakeStream: CursorStream {
    let events: AsyncStream<CursorEvent>
    func cursorEvents() -> AsyncStream<CursorEvent> { events }
}

/// The whole overlay with fake drawing, frames, shortcut and permissions.
@MainActor
private final class OverlayHarness {
    let directory = FakeDirectory()
    let cursors = DeckHarness()
    let prompt = PromptHarness()
    let registrar = FakeRegistrar()
    let calls = Mutex<[String]>([])
    let stopped = Counter()
    let resumed = Counter()
    private(set) var overlay: SeatOverlay!

    init() {
        overlay = SeatOverlay(
            names: SeatNames(directory: directory, text: Localizer(preferences: ["en"])), deck: cursors.deck, ticker: cursors.ticker,
            registrar: registrar, prompts: prompt.center, promptPanel: nil,
            permissions: PermissionCenter(access: FakePermissionAccess()),
            appItems: { [NSMenuItem(title: "Quit", action: nil, keyEquivalent: "")] },
            stopAll: { [unowned self] in
                calls.withLock { $0.append("stop") }
                stopped.add()
            },
            resume: { [unowned self] in
                calls.withLock { $0.append("resume") }
                resumed.add()
            }
        )
    }

    var titles: [String] { overlay.menuItems.map(\.title) }
    var details: [String] { overlay.menuItems.compactMap(\.subtitle) }

    func press(_ index: Int) {
        let item = overlay.menuItems[index]
        if item.isEnabled, let action = item.action { _ = item.target?.perform(action) }
    }
}

@MainActor
struct OverlayTests {
    private let harness = OverlayHarness()
    private var overlay: SeatOverlay { harness.overlay }
    private let seat = Fixture.seat(0)

    @Test func theMenuShowsWhatEachSeatDoesAndWhere() {
        #expect(harness.titles.contains("No agents connected"))
        overlay.apply(.opened(seat))
        #expect(harness.details == ["No window assigned"])
        overlay.apply(.leased(seat, Fixture.window))
        overlay.apply(Fixture.acting(seat, nil, .typeText))
        #expect(harness.titles.contains("Agent 1"))
        #expect(harness.details == ["Typing: \u{2068}Editor\u{2069}, \u{2068}Notes\u{2069}"])
        overlay.apply(.finished(Fixture.receipt(seat, .uncertain(Observation("sent")))))
        #expect(harness.details.first?.hasPrefix("Result not confirmed") == true)
        #expect(harness.titles.last == "Quit")
    }

    @Test func stopAndResumeNeverChangePlace() {
        let fixed = Array(overlay.menuItems.prefix(3))
        #expect(fixed.map(\.isEnabled) == [false, true, false])
        overlay.apply(.opened(seat))
        overlay.apply(.inputStuck(Fixture.window, unreleased: [.cdp]))
        overlay.apply(.stopped(epoch: 1))
        #expect(Array(overlay.menuItems.prefix(3)) == fixed)
        #expect(fixed.map(\.isEnabled) == [false, false, true])
        #expect(fixed[0].title == "Stopped. No agent acts until you resume.")
        overlay.apply(.resumed)
        #expect(fixed.map(\.isEnabled) == [false, true, false])
    }

    @Test func stuckInputNamesItsWindowUntilTheWindowIsGone() {
        overlay.apply(.inputStuck(Fixture.window, unreleased: [.cdp]))
        #expect(harness.titles.contains("A button or key may still be held down"))
        #expect(harness.details.contains { $0.contains("Editor") && $0.contains("Notes") })
        harness.directory.windows = [:]
        overlay.menuItems[0].menu?.update()
        overlay.apply(.opened(seat))
        #expect(!harness.titles.contains("A button or key may still be held down"))
    }

    @Test func stopFromTheMenuStopsAndClosesPrompts() async throws {
        let task = try await harness.prompt.ask()
        harness.press(1)
        #expect(!harness.prompt.surface.isVisible)
        #expect(try await within { await task.value } == .unanswered)
        try await harness.stopped.wait()
        #expect(harness.calls.withLock { $0 } == ["stop"])
    }

    @Test func aStopFromElsewhereClosesPromptsToo() async throws {
        let task = try await harness.prompt.ask()
        overlay.apply(.stopped(epoch: 1))
        #expect(try await within { await task.value } == .unanswered)
    }

    @Test func resumeNeedsAStoppedEngineAndAHardwareClick() async throws {
        #expect(overlay.askToResume() == nil)
        overlay.apply(.stopped(epoch: 1))
        harness.press(2)
        try await harness.prompt.surface.shown.wait()
        #expect(harness.prompt.surface.history.last?.subject == .resume)
        harness.prompt.settle()
        harness.prompt.click(.approve, input: harness.prompt.hardware.postedClick())
        #expect(harness.prompt.surface.isVisible)
        #expect(harness.resumed.count == 0)
        harness.prompt.click(.approve)
        try await harness.resumed.wait()
        #expect(harness.calls.withLock { $0 } == ["resume"])
    }

    @Test func aStopWhileTheResumePromptIsOpenWins() async throws {
        overlay.apply(.stopped(epoch: 1))
        let resume = try #require(overlay.askToResume())
        try await harness.prompt.surface.shown.wait()
        harness.registrar.press()
        overlay.follow(FakeStream(events: AsyncStream { $0.finish() }))
        harness.press(1)
        let stop = overlay.stop()
        try await within { await stop.value }
        try await within { await resume.value }
        #expect(harness.resumed.count == 0)
    }

    @Test func theShortcutStopsAndNeverResumes() async throws {
        overlay.follow(FakeStream(events: AsyncStream { $0.finish() }))
        #expect(overlay.menuItems[1].title.hasSuffix(KeyCombination.stopCandidates[0].symbols))
        harness.registrar.press()
        try await harness.stopped.wait()
        overlay.apply(.stopped(epoch: 1))
        harness.registrar.press()
        try await harness.stopped.wait(for: 2)
        #expect(harness.calls.withLock { $0 } == ["stop", "stop"])
        #expect(harness.prompt.surface.history.isEmpty)
        overlay.shutDown()
        #expect(harness.registrar.registered == nil)
    }

    @Test func aTakenShortcutIsReplacedAndReported() {
        let candidates = KeyCombination.stopCandidates
        harness.registrar.taken = [candidates[0]]
        overlay.follow(FakeStream(events: AsyncStream { $0.finish() }))
        #expect(harness.registrar.registered == candidates[1])
        #expect(harness.titles.contains("\(candidates[0].symbols) is already in use. The stop shortcut is \(candidates[1].symbols)."))

        harness.registrar.taken = Set(candidates)
        overlay.follow(FakeStream(events: AsyncStream { $0.finish() }))
        #expect(harness.registrar.registered == nil)
        #expect(overlay.menuItems[1].title == "Stop All Agents")
        #expect(harness.titles.contains("No stop shortcut: every combination is in use. Stop from this menu."))
    }

    @Test func cursorsFollowTheStreamAndRestWithoutLinksOrTimers() async throws {
        let (events, engine) = AsyncStream<CursorEvent>.makeStream()
        overlay.follow(FakeStream(events: events))
        #expect(overlay.activity == OverlayActivity(displayLinks: 0, timers: 0))
        engine.yield(.opened(seat))
        engine.yield(.leased(seat, Fixture.window))
        engine.yield(Fixture.acting(seat, .point(WindowPoint(x: 10, y: 20))))
        // The stop's prompt handling marks that every earlier event was applied.
        let marker = try await harness.prompt.ask()
        engine.yield(.stopped(epoch: 1))
        _ = try await within { await marker.value }

        #expect(overlay.activity.displayLinks == 1)
        harness.cursors.ticker.tick(1)
        harness.cursors.ticker.tick(2)
        #expect(harness.cursors.surface(slot: 0)?.tip == CGPoint(x: 110, y: 120))
        #expect(overlay.activity == OverlayActivity(displayLinks: 0, timers: 0))
    }

    @Test func closingASeatWhileItsCursorMovesRemovesTheCursor() throws {
        overlay.apply(.opened(seat))
        overlay.apply(.leased(seat, Fixture.window))
        overlay.apply(Fixture.acting(seat, .point(WindowPoint(x: 10, y: 20))))
        #expect(overlay.activity.displayLinks == 1)
        let surface = try #require(harness.cursors.surface(slot: 0))
        overlay.apply(.closed(seat))
        overlay.apply(.finished(Fixture.receipt(seat, .stopped(.seatClosed, eventsPosted: 1))))
        #expect(surface.isClosed)
        #expect(harness.cursors.surface(slot: 0) == nil)
        #expect(overlay.activity.displayLinks == 0)
        #expect(harness.titles.contains("No agents connected"))
    }

    @Test func aRenamedSeatShowsItsNewName() {
        overlay.apply(.opened(seat))
        overlay.apply(.leased(seat, Fixture.window))
        harness.directory.names[seat] = "Writer\u{202E}\n" + String(repeating: "x", count: 100)
        overlay.apply(Fixture.acting(seat, .point(WindowPoint(x: 10, y: 20))))
        #expect(harness.cursors.surface(slot: 0)?.style.name == "Writer " + String(repeating: "x", count: 17) + "\u{2026}")
    }

    @Test func aDisplayChangePutsCursorsBackOnTheirWindows() {
        overlay.apply(.opened(seat))
        overlay.apply(.leased(seat, Fixture.window))
        harness.directory.windows[Fixture.window] = WindowDescription(
            appName: "Editor", title: "Notes", frame: CGRect(x: 0, y: 0, width: 200, height: 100)
        )
        overlay.displaysChanged()
        #expect(harness.cursors.surface(slot: 0)?.tip == CGPoint(x: 100, y: 50))
    }

    @Test func shuttingDownDeniesPromptsAndRemovesCursors() async throws {
        overlay.apply(.opened(seat))
        overlay.apply(.leased(seat, Fixture.window))
        let surface = try #require(harness.cursors.surface(slot: 0))
        let task = try await harness.prompt.ask()
        overlay.shutDown()
        #expect(try await within { await task.value } == .unanswered)
        #expect(surface.isClosed)
        #expect(overlay.activity == OverlayActivity(displayLinks: 0, timers: 0))
    }
}

@MainActor
struct StopControlTests {
    @Test func aStopDuringAResumeIsSentAtOnceAndAgainAfterIt() async throws {
        let calls = Mutex<[String]>([])
        let resumeEntered = Counter()
        let stopSent = Counter()
        let release = Counter()
        let control = StopControl(
            stopAll: {
                calls.withLock { $0.append("stop") }
                stopSent.add()
            },
            resumeAll: {
                resumeEntered.add()
                try? await release.wait()
                calls.withLock { $0.append("resume") }
            }
        )
        control.resume()
        try await resumeEntered.wait()
        let stop = control.stop()
        try await stopSent.wait()
        #expect(calls.withLock { $0 } == ["stop"])
        release.add()
        try await within { await stop.value }
        #expect(calls.withLock { $0 } == ["stop", "resume", "stop"])
    }

    @Test func aResumeThatHasNotStartedIsDroppedByAStop() async throws {
        let resumed = Counter()
        let control = StopControl(stopAll: {}, resumeAll: { resumed.add() })
        let resume = control.resume()
        let stop = control.stop()
        try await within { await resume.value }
        try await within { await stop.value }
        #expect(resumed.count == 0)
    }
}

struct SeatBoardTests {
    @Test func aReceiptAfterClosingDoesNotBringTheSeatBack() {
        var board = SeatBoard()
        board.apply(.opened(Fixture.seat(0)))
        board.apply(.closed(Fixture.seat(0)))
        board.apply(.finished(Fixture.receipt(Fixture.seat(0), .refused(.busy))))
        board.apply(.leased(Fixture.seat(0), nil))
        #expect(board.seats.isEmpty)
    }

    @Test func droppedEventsAreMadeUpForByLaterOnes() {
        var board = SeatBoard()
        board.apply(.leased(Fixture.seat(0), Fixture.window))
        #expect(board.seats.map(\.lease) == [Fixture.window])
        board.apply(Fixture.acting(Fixture.seat(0, serial: 9), nil))
        #expect(board.seats.map(\.id) == [Fixture.seat(0, serial: 9)])
    }

    @Test func aNewLeaseForgetsTheOldTarget() {
        var board = SeatBoard()
        let seat = Fixture.seat(0)
        board.apply(Fixture.acting(seat, .point(WindowPoint(x: 1, y: 1))))
        #expect(board[seat]?.target != nil)
        board.apply(.leased(seat, Fixture.otherWindow))
        #expect(board[seat] == SeatBoard.Seat(id: seat, lease: Fixture.otherWindow))
    }
}

@MainActor
struct PermissionTests {
    let access = FakePermissionAccess()

    @Test func inputMonitoringIsRequestedOnlyWithTheSecondMouse() {
        let center = PermissionCenter(access: access)
        #expect(center.rows.map(\.permission) == [.accessibility, .screenRecording])
        center.request(.inputMonitoring)
        #expect(access.requests.isEmpty)
        center.setSecondMouseEnabled(true)
        center.setSecondMouseEnabled(true)
        #expect(access.requests == [.inputMonitoring])
        #expect(center.rows.map(\.permission).contains(.inputMonitoring))
        center.setSecondMouseEnabled(false)
        #expect(!center.rows.map(\.permission).contains(.inputMonitoring))
    }

    @Test func aSecondRequestOpensSettingsAndAGrantNeedsNone() {
        let center = PermissionCenter(access: access)
        center.request(.accessibility)
        center.request(.accessibility)
        access.granted = [.screenRecording]
        center.request(.screenRecording)
        #expect(access.requests == [.accessibility])
        #expect(access.settings == [.accessibility])
        #expect(center.rows.map(\.isGranted) == [false, true])
    }
}
