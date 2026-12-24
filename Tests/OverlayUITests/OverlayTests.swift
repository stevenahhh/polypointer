import AppKit
import SeatCore
import SeatEngine
import Synchronization
import Testing
@testable import OverlayUI

/// The whole overlay with fake drawing, frames, shortcut and permissions.
@MainActor
private final class OverlayHarness {
    let directory = FakeDirectory()
    let cursors = DeckHarness()
    let prompt = PromptHarness()
    let registrar = FakeRegistrar()
    let control: FakeControl
    private(set) var overlay: SeatOverlay!
    private var board = SeatBoard()

    /// `engine` replaces the fake engine.
    init(engine: (any SeatControl)? = nil) {
        control = FakeControl()
        overlay = SeatOverlay(
            control: engine ?? control, names: SeatNames(directory: directory, text: Localizer(preferences: ["en"])),
            deck: cursors.deck, ticker: cursors.ticker, registrar: registrar, prompts: prompt.center, promptPanel: nil,
            permissions: PermissionCenter(access: FakePermissionAccess()),
            appItems: { [NSMenuItem(title: "Quit", action: nil, keyEquivalent: "")] }
        )
    }

    /// Shows the state after `event`, with an engine that agrees with the event.
    func apply(_ event: CursorEvent) {
        let state = control.state.withLock { state in
            switch event {
            case .leased(let seat, let window): state.leases[seat] = window
            case .acting(let seat, let window, _, _, _): state.leases[seat] = window
            case .closed(let seat): state.leases[seat] = nil
            case .stopped: state.isStopped = true
            case .resumed: state.isStopped = false
            case .opened, .finished, .inputStuck: break
            }
            return state
        }
        board.apply(event)
        var shown = board
        shown.reconcile(isStopped: state.isStopped, leases: state.leases)
        overlay.show(shown)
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

    @Test func theMenuSaysWhenTheStateIsUnknown() {
        #expect(harness.titles.first == "Checking whether agents can act\u{2026}")
        #expect(overlay.menuItems[1].isEnabled)
        #expect(!overlay.menuItems[2].isEnabled)
    }

    @Test func theMenuShowsWhatEachSeatDoesAndWhere() {
        #expect(harness.titles.contains("No agents connected"))
        harness.apply(.opened(seat))
        #expect(harness.details == ["No window assigned"])
        harness.apply(.leased(seat, Fixture.window))
        harness.apply(Fixture.acting(seat, nil, .typeText))
        #expect(harness.titles.contains("Agent 1"))
        #expect(harness.details == ["Typing: \u{2068}Editor\u{2069}, \u{2068}Notes\u{2069}"])
        harness.apply(.finished(Fixture.receipt(seat, .uncertain(Observation("sent")))))
        #expect(harness.details.first?.hasPrefix("Result not confirmed") == true)
        #expect(harness.titles.last == "Quit")
    }

    @Test func stopAndResumeNeverChangePlace() {
        let fixed = Array(overlay.menuItems.prefix(3))
        #expect(fixed.map(\.isEnabled) == [false, true, false])
        harness.apply(.opened(seat))
        harness.apply(.inputStuck(Fixture.window, unreleased: [.cdp]))
        harness.apply(.stopped(epoch: 1))
        #expect(Array(overlay.menuItems.prefix(3)) == fixed)
        #expect(fixed.map(\.isEnabled) == [false, true, true])
        #expect(fixed[0].title == "Stopped. No agent acts until you resume.")
        harness.apply(.resumed)
        #expect(fixed.map(\.isEnabled) == [false, true, false])
    }

    @Test func stuckInputNamesItsWindowUntilTheWindowIsGone() {
        harness.apply(.inputStuck(Fixture.window, unreleased: [.cdp]))
        #expect(harness.titles.contains("A button or key may still be held down"))
        #expect(harness.details.contains { $0.contains("Editor") && $0.contains("Notes") })
        harness.directory.windows = [:]
        overlay.menuItems[0].menu?.update()
        harness.apply(.opened(seat))
        #expect(!harness.titles.contains("A button or key may still be held down"))
    }

    @Test func stopFromTheMenuStopsAndClosesPrompts() async throws {
        let task = try await harness.prompt.ask()
        harness.press(1)
        #expect(!harness.prompt.surface.isVisible)
        #expect(try await within { await task.value } == .unanswered)
        try await harness.control.stopped.wait()
        #expect(harness.control.calls == ["stop"])
    }

    @Test func aStopFromElsewhereClosesPromptsToo() async throws {
        let task = try await harness.prompt.ask()
        harness.apply(.stopped(epoch: 1))
        #expect(try await within { await task.value } == .unanswered)
    }

    @Test func resumeNeedsAStoppedEngineAndAHardwareClick() async throws {
        #expect(overlay.askToResume() == nil)
        harness.apply(.stopped(epoch: 1))
        harness.press(2)
        try await harness.prompt.surface.shown.wait()
        #expect(harness.prompt.surface.history.last?.subject == .resume)
        harness.prompt.settle()
        harness.prompt.click(.approve, input: harness.prompt.hardware.postedClick())
        #expect(harness.prompt.surface.isVisible)
        #expect(harness.control.resumed.count == 0)
        harness.prompt.click(.approve)
        try await harness.control.resumed.wait()
        #expect(harness.control.calls == ["resume"])
    }

    @Test func aStopWhileTheResumePromptIsOpenWins() async throws {
        harness.apply(.stopped(epoch: 1))
        let resume = try #require(overlay.askToResume())
        try await harness.prompt.surface.shown.wait()
        harness.registrar.press()
        overlay.follow()
        harness.press(1)
        let stop = overlay.stopAll()
        try await within { await stop.value }
        try await within { await resume.value }
        #expect(harness.control.resumed.count == 0)
    }

    @Test func aStopFromElsewhereRightAfterTheApprovingClickWins() async throws {
        harness.apply(.stopped(epoch: 1))
        let resume = try #require(overlay.askToResume())
        try await harness.prompt.surface.shown.wait()
        harness.prompt.settle()
        harness.prompt.click(.approve)
        harness.apply(.stopped(epoch: 2))
        try await within { await resume.value }
        #expect(harness.control.resumed.count == 0)
    }

    @Test func theShortcutStopsAndNeverResumes() async throws {
        overlay.follow()
        #expect(overlay.menuItems[1].title.hasSuffix(KeyCombination.stopCandidates[0].symbols))
        harness.registrar.press()
        try await harness.control.stopped.wait()
        harness.apply(.stopped(epoch: 1))
        harness.registrar.press()
        try await harness.control.stopped.wait(for: 2)
        #expect(harness.control.calls == ["stop", "stop"])
        #expect(harness.prompt.surface.history.isEmpty)
        overlay.shutDown()
        #expect(harness.registrar.registered == nil)
    }

    @Test func aTakenShortcutIsReplacedAndReported() {
        let candidates = KeyCombination.stopCandidates
        harness.registrar.taken = [candidates[0]]
        overlay.follow()
        #expect(harness.registrar.registered == candidates[1])
        #expect(harness.titles.contains("\(candidates[0].symbols) is already in use. The stop shortcut is \(candidates[1].symbols)."))

        let other = OverlayHarness()
        other.registrar.taken = Set(candidates)
        other.overlay.follow()
        #expect(other.registrar.registered == nil)
        #expect(other.overlay.menuItems[1].title == "Stop All Agents")
        #expect(other.titles.contains("No stop shortcut: every combination is in use. Stop from this menu."))
    }

    @Test func cursorsFollowTheEngineAndRestWithoutLinksOrTimers() async throws {
        #expect(overlay.activity == OverlayActivity(displayLinks: 0, timers: 0))
        let marker = try await harness.prompt.ask()
        let waiting = try await harness.prompt.ask()
        #expect(overlay.activity.timers == 1)
        harness.control.state.withLock { $0.leases[seat] = Fixture.window }
        let send = harness.control.send
        send.yield(.opened(seat))
        send.yield(.leased(seat, Fixture.window))
        send.yield(Fixture.acting(seat, .point(WindowPoint(x: 10, y: 20))))
        send.yield(.stopped(epoch: 1))
        overlay.follow()
        // Events may arrive in several steps. The last one closes the prompts, so all are shown now.
        _ = try await within { await marker.value }
        _ = try await within { await waiting.value }
        harness.cursors.ticker.tick(1)
        harness.cursors.ticker.tick(2)
        #expect(harness.cursors.surface(slot: 0)?.tip == CGPoint(x: 110, y: 120))
        try await harness.prompt.timersEnd()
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
        #expect(harness.titles.contains("No agents connected"))
    }

    @Test func aRenamedSeatShowsItsNewName() {
        harness.apply(.opened(seat))
        harness.apply(.leased(seat, Fixture.window))
        harness.directory.names[seat] = "Writer\u{202E}\n" + String(repeating: "x", count: 100)
        harness.apply(Fixture.acting(seat, .point(WindowPoint(x: 10, y: 20))))
        #expect(harness.cursors.surface(slot: 0)?.style.name == "Writer " + String(repeating: "x", count: 17) + "\u{2026}")
    }

    @Test func aDisplayChangePutsCursorsBackOnTheirWindows() {
        harness.apply(.opened(seat))
        harness.apply(.leased(seat, Fixture.window))
        harness.directory.windows[Fixture.window] = WindowDescription(
            appName: "Editor", title: "Notes", frame: CGRect(x: 0, y: 0, width: 200, height: 100)
        )
        overlay.displaysChanged()
        #expect(harness.cursors.surface(slot: 0)?.tip == CGPoint(x: 100, y: 50))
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
        try await harness.prompt.timersEnd()
        #expect(overlay.activity == OverlayActivity(displayLinks: 0, timers: 0))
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
        let panel = PromptPanel(names: names, displays: { cursors.displays }, activeDisplay: { cursors.displays.last?.id }, present: { _, _ in shown.add() })
        let center = PromptCenter(
            clock: FakeClock(), timeout: .seconds(60), engineTimeout: .seconds(60), policy: hardware.policy, surface: panel
        )
        panel.center = center
        let overlay = SeatOverlay(
            control: harness.control, names: names, deck: harness.cursors.deck, ticker: harness.cursors.ticker,
            registrar: harness.registrar, prompts: center, promptPanel: panel,
            permissions: PermissionCenter(access: FakePermissionAccess()), appItems: { [] }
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

private struct NoFocus: HumanFocusSource { let humanKeyWindow: SeatCore.WindowRef? = nil }

/// The real engine with a stream whose reader was too slow.
private struct LateReader: SeatControl {
    let host: SeatHost
    let events: AsyncStream<CursorEvent>

    func stopAll() async { await host.stopAll() }
    func resume() async { await host.resume() }
    var isStopped: Bool { get async { await host.isStopped } }
    func leasedWindow(for seat: SeatID) async -> SeatCore.WindowRef? { await host.leasedWindow(for: seat) }
    func cursorEvents() -> AsyncStream<CursorEvent> { events }
}

@MainActor
struct RealEngineTests {
    private func host() throws -> SeatHost {
        SeatHost(backends: [], humanFocus: NoFocus(), denyList: try .bundled(), clock: FakeClock())
    }

    /// More events than the engine keeps for a slow reader.
    private func flood(_ host: SeatHost, _ seat: SeatID) async throws {
        try await within {
            for _ in 0..<300 { _ = await host.engine.perform(.hover(.point(WindowPoint(x: 0, y: 0))), seat: seat) }
        }
    }

    private func firstState(_ control: any SeatControl) async throws -> SeatBoard {
        let (states, shown) = AsyncStream<SeatBoard>.makeStream()
        let tasks = EngineWatch(control: control).start { shown.yield($0) }
        defer { for task in tasks { task.cancel() } }
        return try #require(try await within { await states.first { _ in true } })
    }

    @Test func aStopRightAfterTheApprovingClickWins() async throws {
        let host = try host()
        let harness = OverlayHarness(engine: host)
        await host.stopAll()
        harness.apply(.stopped(epoch: 1))
        let resume = try #require(harness.overlay.askToResume())
        try await harness.prompt.surface.shown.wait()
        harness.prompt.settle()
        harness.prompt.click(.approve)
        let stop = harness.overlay.stopAll()
        try await within { await stop.value }
        try await within { await resume.value }
        #expect(await host.isStopped)
    }

    @Test(arguments: [true, false])
    func theStopStateIsRightAfterItsEventWasLost(isStopped: Bool) async throws {
        let host = try host()
        if !isStopped { await host.stopAll() }
        let seat = try await host.engine.openSeat()
        let events = host.cursorEvents()
        if isStopped { await host.stopAll() } else { await host.resume() }
        try await flood(host, seat)
        #expect(try await firstState(LateReader(host: host, events: events)).isStopped == isStopped)
    }

    @Test func aLeasedSeatIsShownAfterItsOpeningWasLost() async throws {
        let host = try host()
        let events = host.cursorEvents()
        let seat = try await host.engine.openSeat()
        try await host.engine.lease(LeaseCandidate(window: Fixture.window, bundleIdentifier: "com.example.editor"), for: seat)
        try await flood(host, seat)
        let control = LateReader(host: host, events: events)
        let (states, shown) = AsyncStream<SeatBoard>.makeStream()
        let tasks = EngineWatch(control: control).start { shown.yield($0) }
        defer { for task in tasks { task.cancel() } }
        let state = try await within { await states.first { !$0.seats.isEmpty } }
        #expect(state?.seats.map(\.id) == [seat])
        #expect(state?.seats.map(\.lease) == [Fixture.window])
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
        control.resume(decidedAfter: control.mark)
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
        let resume = control.resume(decidedAfter: control.mark)
        let stop = control.stop()
        try await within { await resume.value }
        try await within { await stop.value }
        #expect(resumed.count == 0)
    }

    @Test func aResumeDecidedBeforeAStopIsDroppedEvenIfItIsSentLater() async throws {
        let resumed = Counter()
        let control = StopControl(stopAll: {}, resumeAll: { resumed.add() })
        let mark = control.mark
        control.stop()
        try await within { await control.resume(decidedAfter: mark).value }
        #expect(resumed.count == 0)
        let later = control.mark
        control.noteStop()
        try await within { await control.resume(decidedAfter: later).value }
        #expect(resumed.count == 0)
    }

    @Test func aResumeWaitsForAnEarlierStopAndANewStopWaitsForNothing() async throws {
        let calls = Mutex<[String]>([])
        let entered = Counter()
        let release = Counter()
        let control = StopControl(
            stopAll: {
                entered.add()
                try? await release.wait()
                calls.withLock { $0.append("stop") }
            },
            resumeAll: { @MainActor in calls.withLock { $0.append("resume") } }
        )
        control.stop()
        control.stop()
        try await entered.wait(for: 2)
        let resume = control.resume(decidedAfter: control.mark)
        // Queued behind the resume on this actor, so the resume has had its turn when this ends.
        try await within { await Task { @MainActor in }.value }
        #expect(calls.withLock { $0 }.isEmpty)
        release.add()
        try await within { await resume.value }
        #expect(calls.withLock { $0 } == ["stop", "stop", "resume"])
    }
}

struct SeatBoardTests {
    @Test func onlyTheEngineSaysWhetherItIsStopped() {
        var board = SeatBoard()
        board.apply(.stopped(epoch: 3))
        #expect(board.isStopped == nil)
        board.reconcile(isStopped: false, leases: [:])
        board.apply(.stopped(epoch: 4))
        #expect(board.isStopped == false)
        #expect(board.stopEpoch == 4)
    }

    @Test func leasesAndStuckInputFollowTheEngine() {
        var board = SeatBoard()
        let seat = Fixture.seat(0)
        board.apply(Fixture.acting(seat, .point(WindowPoint(x: 1, y: 1))))
        board.apply(.inputStuck(Fixture.otherWindow, unreleased: [.cdp]))
        board.reconcile(isStopped: false, leases: [seat: Fixture.otherWindow])
        #expect(board[seat] == SeatBoard.Seat(id: seat, lease: Fixture.otherWindow))
        #expect(board.stuck.isEmpty)
        board.reconcile(isStopped: false, leases: [:])
        #expect(board[seat]?.lease == nil)
    }

    @Test func aReceiptAfterClosingDoesNotBringTheSeatBack() {
        var board = SeatBoard()
        board.apply(.opened(Fixture.seat(0)))
        board.apply(.closed(Fixture.seat(0)))
        board.apply(.finished(Fixture.receipt(Fixture.seat(0), .refused(.busy))))
        board.apply(.leased(Fixture.seat(0), nil))
        #expect(board.mentioned == [Fixture.seat(0)])
        board.reconcile(isStopped: false, leases: [:])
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
