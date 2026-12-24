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
    private var traces = SeatTraces()

    /// `engine` replaces the fake engine.
    init(engine: (any SeatControl)? = nil) {
        control = FakeControl()
        overlay = SeatOverlay(
            control: engine ?? control, clock: InstantClock(), names: SeatNames(directory: directory, text: Localizer(preferences: ["en"])),
            deck: cursors.deck, ticker: cursors.ticker, registrar: registrar, prompts: prompt.center, promptPanel: nil,
            permissions: PermissionCenter(access: FakePermissionAccess()),
            appItems: { [NSMenuItem(title: "Quit", action: nil, keyEquivalent: "")] }
        )
    }

    /// The change happens in the engine, and the overlay shows the state after it.
    func apply(_ event: CursorEvent) {
        traces.apply(control.change(event))
        showEngine()
    }

    func showEngine() { overlay.show(SeatBoard(snapshot: control.truth, traces: traces)) }

    /// Returns once no timer runs; pauses and cancelled timers end by themselves.
    func timersEnd() async throws {
        try await within { [overlay = overlay!] in while await overlay.activity.timers > 0 { await Task.yield() } }
    }

    var titles: [String] { overlay.menuItems.map(\.title) }
    var details: [String] { overlay.menuItems.compactMap(\.subtitle) }

    func press(_ index: Int) {
        let item = overlay.menuItems[index]
        if item.isEnabled, let action = item.action { _ = item.target?.perform(action, with: item) }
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

    @Test func anActionThatWaitsForApprovalSaysSo() async throws {
        harness.apply(.opened(seat))
        harness.apply(Fixture.acting(seat, nil))
        #expect(harness.details.first?.hasPrefix("Clicking") == true)
        let request = try await harness.prompt.ask()
        #expect(harness.details == ["Waiting for your approval: \u{2068}Editor\u{2069}, \u{2068}Notes\u{2069}"])
        harness.prompt.settle()
        harness.prompt.click(.approve)
        #expect(harness.details.first?.hasPrefix("Clicking") == true)
        _ = try await within { await request.value }
    }

    private static let heldNote = "Connection requests on hold. Choose a program, then connect again from it."
    private static let chosenNote = "Checked: connect again from the program within 5 minutes."
    private static let moreNote = "More programs are waiting."

    private func connect(_ app: ConnectingApp) async throws -> PromptAnswer {
        try await within { await overlay.prompts.askToConnect(app, within: .seconds(60)) }
    }

    private func deny(_ app: ConnectingApp) async throws {
        let task = try await harness.prompt.ask(.newApp(app))
        harness.prompt.settle()
        harness.prompt.click(.deny)
        #expect(try await within { await task.value } == .denied)
    }

    private func openMenu() throws -> NSMenu {
        let menu = try #require(overlay.menuItems[0].menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.delegate?.menuWillOpen?(menu)
        return menu
    }

    private func close(_ menu: NSMenu) { menu.delegate?.menuDidClose?(menu) }

    @Test func theMenuListsHeldRequestsAndShowsTheChoice() async throws {
        let tool = Fixture.app(.team(identifier: "com.example.tool", team: "ABCDE12345"), name: "Tool\nApple", path: "/tmp/tool")
        let system = Fixture.app(.apple(identifier: "com.apple.Terminal"), name: "Terminal", path: "/bin/zsh")
        for app in [tool, system] { try await deny(app) }
        #expect(!harness.titles.contains(Self.heldNote))
        for app in [tool, system] { #expect(try await connect(app) == .onHold) }

        var menu = try openMenu()
        let start = try #require(harness.titles.firstIndex(of: Self.heldNote))
        #expect(harness.titles[(start + 1)...(start + 2)] == ["Developer team \u{2068}ABCDE12345\u{2069}", "Apple"])
        #expect(overlay.menuItems[start + 1].subtitle == "\u{2068}Tool Apple\u{2069}, \u{2068}/tmp/tool\u{2069}")
        #expect(overlay.menuItems[start + 2].subtitle == "\u{2068}Terminal\u{2069}, \u{2068}/bin/zsh\u{2069}")
        #expect(!harness.titles.contains(Self.chosenNote) && !harness.titles.contains(Self.moreNote))
        harness.press(start + 1)
        close(menu)

        menu = try openMenu()
        #expect(harness.titles.contains(Self.chosenNote))
        #expect(overlay.menuItems[start + 1].state == .on && !overlay.menuItems[start + 1].isEnabled)
        #expect(overlay.menuItems[start + 2].state == .off && overlay.menuItems[start + 2].isEnabled)
        close(menu)
        #expect(harness.prompt.surface.history.count == 2)
        try await deny(tool)
        #expect(harness.prompt.surface.history.count == 3)
        #expect(try await connect(tool) == .onHold)
    }

    @Test func heldRowsStayInPlaceWhileTheMenuIsOpen() async throws {
        let apps = (0..<4).map { Fixture.app(.apple(identifier: "com.apple.tool\($0)"), name: "Tool \($0)") }
        for app in apps { try await deny(app) }
        for app in apps { #expect(try await connect(app) == .onHold) }
        let menu = try openMenu()
        let start = try #require(harness.titles.firstIndex(of: Self.heldNote))
        func rows() -> [String?] { overlay.menuItems[(start + 1)...(start + 4)].map(\.subtitle) }
        let before = rows()
        // It never had a prompt, so it goes to the top of the list, and everything above can change.
        #expect(try await connect(Fixture.app(.unproven, name: "New")) == .onHold)
        harness.apply(.inputStuck(Fixture.window, unreleased: [.cdp]))
        harness.apply(.opened(seat))
        #expect(rows() == before)
        #expect(harness.titles.contains(Self.moreNote))
        close(menu)

        _ = try openMenu()
        #expect(rows().first == "\u{2068}New\u{2069}")
        #expect(harness.titles.firstIndex(of: Self.heldNote) == start)
    }

    @Test func everyPartOfTheMenuIsDividedByExactlyOneSeparator() {
        for window in [Fixture.window, Fixture.otherWindow] {
            harness.directory.windows[window] = WindowDescription(
                appName: "Editor", title: "Notes", frame: CGRect(x: 0, y: 0, width: 200, height: 100)
            )
        }
        let names = SeatNames(directory: harness.directory, text: Localizer(preferences: ["en"]))
        let app = Fixture.app(.unproven)
        let heldLists = [
            [], [ConnectionPace.Held(app: app, isChosen: false)], [ConnectionPace.Held(app: app, isChosen: true)],
            (0...MenuModel.maxHeldRows).map { ConnectionPace.Held(app: Fixture.app(.unproven, name: "Tool \($0)"), isChosen: false) },
        ]
        let stuckLists = [[], [Fixture.window], [Fixture.window, Fixture.otherWindow]]
        for held in heldLists {
            for hotKey in [StopHotKey.Status.off, .unavailable] {
                for stuck in stuckLists {
                    for hasSeat in [false, true] {
                        var truth = EngineTruth()
                        if hasSeat { _ = truth.apply(.opened(seat)) }
                        for window in stuck { _ = truth.apply(.inputStuck(window, unreleased: [.cdp])) }
                        let board = SeatBoard(snapshot: truth.snapshot, traces: SeatTraces())
                        let model = MenuModel(board: board, waiting: [], heldBack: held, names: names, hotKey: hotKey)
                        let menu = StatusMenu(
                            text: names.text, stop: {}, resume: {}, openPermissions: {}, choose: { _ in }, appItems: { [] }, refresh: {}
                        )
                        menu.show(model)
                        let parts = menu.menu.items.split(omittingEmptySubsequences: false) { $0.isSeparatorItem }
                        // The notice belongs to the fixed items unless held requests stand between them.
                        let heldParts = held.isEmpty ? 0 : model.notice == nil ? 1 : 2
                        #expect(parts.allSatisfy { !$0.isEmpty }, "\(menu.menu.items.map(\.title))")
                        #expect(parts.count == 3 + heldParts + stuck.count, "\(menu.menu.items.map(\.title))")
                    }
                }
            }
        }
    }

    @Test func aSecondStopFromHereDoesNotUndoALaterResume() async throws {
        try await within { await overlay.stopAll().value }
        harness.showEngine()
        let second = overlay.stopAll()
        let resume = try #require(overlay.askToResume())
        try await harness.prompt.surface.shown.wait()
        try await within { await second.value }
        harness.showEngine()
        #expect(harness.control.truth.stopEpoch == 2)
        #expect(harness.prompt.surface.isVisible)
        harness.prompt.settle()
        harness.prompt.click(.approve)
        try await within { await resume.value }
        #expect(harness.control.calls == ["stop", "stop", "resume"])
    }

    @Test func aForeignStopTheOverlayHasNotSeenStillWins() async throws {
        try await within { await overlay.stopAll().value }
        harness.showEngine()
        let resume = try #require(overlay.askToResume())
        try await harness.prompt.surface.shown.wait()
        _ = harness.control.change(.stopped(epoch: 2))
        harness.prompt.settle()
        harness.prompt.click(.approve)
        try await within { await resume.value }
        #expect(harness.control.calls == ["stop"])

        let later = try #require(overlay.askToResume())
        try await harness.prompt.surface.shown.wait(for: 2)
        harness.showEngine()
        #expect(!harness.prompt.surface.isVisible)
        try await within { await later.value }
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
        try await harness.timersEnd()
        #expect(overlay.activity == OverlayActivity(displayLinks: 0, timers: 0))
    }

    @Test func openingTheMenuAndAConfirmationRequestAskTheEngine() async throws {
        overlay.follow()
        let asked = harness.control.asked
        try await asked.wait()
        let menu = try #require(overlay.menuItems[0].menu)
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
        let panel = PromptPanel(names: names, displays: { cursors.displays }, activeDisplay: { cursors.displays.last?.id }, present: { _, _ in shown.add() })
        let center = PromptCenter(
            clock: FakeClock(), timeout: .seconds(60), engineTimeout: .seconds(60), policy: hardware.policy, surface: panel
        )
        panel.center = center
        let overlay = SeatOverlay(
            control: harness.control, clock: InstantClock(), names: names, deck: harness.cursors.deck, ticker: harness.cursors.ticker,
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

@MainActor
struct RealEngineStopTests {
    @Test func aForeignStopRightBeforeTheResumeIsNotLost() async throws {
        let host = SeatHost(backends: [], humanFocus: NoFocus(), denyList: try .bundled(), clock: FakeClock())
        let control = StopControl(
            stopEpoch: { await host.snapshot().stopEpoch }, stopAll: { await host.stopAll() },
            resumeAll: {
                await host.stopAll()
                await host.resume()
            }
        )
        try await within { await control.stop().value }
        try await within { await control.resume(decidedAfter: control.mark).value }
        #expect(await host.snapshot().isStopped)
    }

    @Test func aResumeWithoutAForeignStopResumes() async throws {
        let host = SeatHost(backends: [], humanFocus: NoFocus(), denyList: try .bundled(), clock: FakeClock())
        let control = StopControl(
            stopEpoch: { await host.snapshot().stopEpoch }, stopAll: { await host.stopAll() }, resumeAll: { await host.resume() }
        )
        try await within { await control.stop().value }
        try await within { await control.stop().value }
        try await within { await control.resume(decidedAfter: control.mark).value }
        #expect(await !host.snapshot().isStopped)
    }

    @Test func aStopRightAfterTheApprovingClickWins() async throws {
        let host = SeatHost(backends: [], humanFocus: NoFocus(), denyList: try .bundled(), clock: FakeClock())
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
        #expect(await host.snapshot().isStopped)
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
            stopEpoch: { 0 },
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
        let control = StopControl(stopEpoch: { 0 }, stopAll: {}, resumeAll: { resumed.add() })
        let resume = control.resume(decidedAfter: control.mark)
        let stop = control.stop()
        try await within { await resume.value }
        try await within { await stop.value }
        #expect(resumed.count == 0)
    }

    @Test func aResumeDecidedBeforeAStopIsDroppedEvenIfItIsSentLater() async throws {
        let resumed = Counter()
        let control = StopControl(stopEpoch: { 0 }, stopAll: {}, resumeAll: { resumed.add() })
        let mark = control.mark
        control.stop()
        try await within { await control.resume(decidedAfter: mark).value }
        #expect(resumed.count == 0)
        let later = control.mark
        #expect(control.noteStops(epoch: 2))
        try await within { await control.resume(decidedAfter: later).value }
        #expect(resumed.count == 0)
    }

    @Test func aResumeWaitsForAnEarlierStopAndANewStopWaitsForNothing() async throws {
        let calls = Mutex<[String]>([])
        let entered = Counter()
        let release = Counter()
        let control = StopControl(
            stopEpoch: { 0 },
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

struct SeatTracesTests {
    private let seat = Fixture.seat(0)
    private let target = Target.point(WindowPoint(x: 1, y: 1))

    private func board(_ events: [CursorEvent], skipping lost: Set<Int> = []) -> SeatBoard {
        var truth = EngineTruth()
        var traces = SeatTraces()
        for (index, event) in events.enumerated() {
            let update = truth.apply(event)
            if !lost.contains(index) { traces.apply(update) }
        }
        return SeatBoard(snapshot: truth.snapshot, traces: traces)
    }

    @Test func resultsAndTargetsComeFromTheEvents() {
        let acting = Fixture.acting(seat, target)
        #expect(board([.opened(seat), acting]).seats == [.init(id: seat, lease: Fixture.window, activity: .acting(.click), target: target)])
        let done = CursorEvent.finished(Fixture.receipt(seat, .refused(.busy)))
        #expect(board([.opened(seat), acting, done]).seats == [.init(id: seat, lease: Fixture.window, activity: .refused, target: target)])
        #expect(board([.opened(seat), acting, done, Fixture.acting(seat, nil)])[seat]?.target == target)
    }

    @Test func nothingFromBeforeAGapIsShown() {
        let done = CursorEvent.finished(Fixture.receipt(seat, .refused(.busy)))
        let events = [.opened(seat), Fixture.acting(seat, target), done, Fixture.acting(seat, nil), done, .resumed]
        #expect(board(events, skipping: [4])[seat] == .init(id: seat, lease: Fixture.window))
    }

    @Test func aNewLeaseForgetsTheOldTarget() {
        let done = CursorEvent.finished(Fixture.receipt(seat, .refused(.busy)))
        let events = [.opened(seat), Fixture.acting(seat, target), done, .leased(seat, Fixture.otherWindow)]
        #expect(board(events)[seat] == .init(id: seat, lease: Fixture.otherWindow))
        // The snapshot can be ahead of the events.
        #expect(board(events, skipping: [3])[seat]?.target == nil)
    }

    @Test func aLateReceiptDoesNotTouchTheNextSeatInItsSlot() {
        let next = Fixture.seat(0, serial: 9)
        let late = CursorEvent.finished(Fixture.receipt(seat, .refused(.busy)))
        let events = [.opened(seat), .closed(seat), .opened(next), Fixture.acting(next, target), late]
        #expect(board(events).seats == [.init(id: next, lease: Fixture.window, activity: .acting(.click), target: target)])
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
