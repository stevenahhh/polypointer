import AppKit
import Carbon.HIToolbox
import SeatCore
import Testing
@testable import OverlayUI

/// The way to stop that needs no look at the screen.
@MainActor
struct StopShortcutTests {
    private let harness = OverlayHarness()
    private var overlay: SeatOverlay { harness.overlay }
    private var registrar: FakeRegistrar { harness.registrar }
    private nonisolated static let candidates = KeyCombination.stopCandidates

    /// What the menu shows beside "Stop". Pressing it is the business of the registrar, also while the menu is open.
    private var shown: KeyCombination? {
        let item = overlay.menu.menu.items[1]
        return Self.candidates.first { $0.menuKey == item.keyEquivalent && $0.menuModifiers == item.keyEquivalentModifierMask }
    }

    @Test(arguments: [0, 1, 2]) func theMenuShowsTheRegisteredShortcut(_ place: Int) {
        registrar.taken = Set(Self.candidates.prefix(place))
        overlay.follow()
        #expect(registrar.registered == Self.candidates[place] && shown == Self.candidates[place])
        registrar.press()
        #expect(harness.control.calls == ["stop"])
    }

    /// What the start page may tell: only a press of the shortcut proves that it works, and only once the engine has stopped.
    @Test(arguments: [true, false]) func thePageVouchesForTheShortcutAfterAPressReachedTheEngine(_ hasAgent: Bool) async throws {
        if hasAgent { harness.apply(.opened(Fixture.seat(0))) }
        overlay.follow()
        // The engine watch must not report to the harness after the test.
        defer { overlay.shutDown() }
        #expect(overlay.startPageContent.shortcutProof == nil)
        registrar.press()
        try await within { [overlay] in while await overlay.shortcutProof == nil { await Task.yield() } }
        #expect(overlay.startPageContent.shortcutProof == (hasAgent ? .agentsStopped : .noAgent))
        #expect(overlay.startPageContent.isStopped)
        #expect(harness.control.calls == ["stop"])
    }

    /// It is registered again when the person comes back, and another app can have taken it by then.
    @Test(arguments: [1, 3]) func thePageVouchesNoMoreForAShortcutThatIsGone(_ taken: Int) async throws {
        overlay.follow()
        defer { overlay.shutDown() }
        registrar.press()
        try await within { [overlay] in while await overlay.shortcutProof == nil { await Task.yield() } }
        overlay.renewStopShortcut()
        #expect(overlay.startPageContent.shortcutProof == .noAgent)
        registrar.taken = Set(Self.candidates.prefix(taken))
        overlay.renewStopShortcut()
        #expect(overlay.startPageContent.shortcutProof == nil)
    }

    @Test func aStopFromTheMenuTheLockOrAnAgentProvesNothing() async throws {
        harness.apply(.opened(Fixture.seat(0)))
        overlay.follow()
        defer { overlay.shutDown() }
        harness.press(1)
        try await harness.control.stopped.wait()
        for cause in [StopCause.screenLocked, .macSlept, .notResponding] { try await within { await overlay.stopAll(for: cause).value } }
        #expect(overlay.startPageContent.shortcutProof == nil)
        #expect(overlay.startPageContent.isStopped)
    }

    @Test func theMenuShowsNoShortcutThatIsNotRegistered() {
        registrar.taken = Set(Self.candidates)
        overlay.follow()
        #expect(overlay.menu.menu.items[1].keyEquivalent.isEmpty)
    }

    /// An open menu fetches its events like this and leaves the press in the queue, as on the screen on 2026-12-25. The
    /// press here is put only into the queue of this process. That macOS puts a real one there while a real menu is
    /// open cannot be shown without a screen: that is case 10a.
    @Test func aPressInTheQueueIsHeardWhileEventsAreTracked() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let registrar = SystemHotKeyRegistrar(), unused = KeyCombination(
            keyCode: UInt32(kVK_F19), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey), symbols: "F19", menuKey: "x")
        var presses = 0
        try #require(registrar.register(unused) { presses += 1 })
        defer { registrar.unregister(unused) }
        var event: EventRef?
        try #require(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), GetCurrentEventTime(), 0, &event) == noErr)
        try #require(PostEventToQueue(GetMainEventQueue(), event, EventPriority(kEventPriorityStandard)) == noErr)
        let limit = Date(timeIntervalSinceNow: 1)
        while presses == 0, Date() < limit {
            _ = NSApp.nextEvent(
                matching: [.leftMouseDown, .leftMouseUp, .mouseMoved, .keyDown, .keyUp], until: Date(timeIntervalSinceNow: 0.05),
                inMode: .eventTracking, dequeue: true)
        }
        #expect(presses == 1)
    }

    enum Look: CaseIterable { case menuOpens, personIsBack }

    private func look(_ look: Look) throws {
        switch look {
        case .menuOpens:
            let menu = try #require(overlay.menu.menu.items[0].menu)
            menu.delegate?.menuNeedsUpdate?(menu)
        case .personIsBack: overlay.renewStopShortcut()
        }
    }

    @Test(arguments: Look.allCases) func theWantedShortcutIsTakenOnceItIsFree(_ look: Look) throws {
        registrar.taken = [Self.candidates[0]]
        overlay.follow()
        try self.look(look)
        #expect(registrar.registered == Self.candidates[1])
        registrar.taken = []
        try self.look(look)
        #expect(registrar.registered == Self.candidates[0])
        #expect(registrar.history.allSatisfy { $0.count <= 1 })
        #expect(!harness.titles.contains { $0.contains("is already in use") })
        #expect(shown == Self.candidates[0])
        registrar.press()
        #expect(harness.control.calls == ["stop"])
    }

    @Test(arguments: Look.allCases) func aShortcutThatWasLostWithoutNewsWorksAgain(_ look: Look) throws {
        overlay.follow()
        registrar.loseSilently()
        registrar.press()
        #expect(harness.control.calls.isEmpty)
        try self.look(look)
        registrar.press()
        #expect(harness.control.calls == ["stop"])
    }

    @Test(arguments: Look.allCases) func aShortcutTakenByAnotherAppIsReplacedAndReported(_ look: Look) throws {
        overlay.follow()
        registrar.taken = [Self.candidates[0]]
        try self.look(look)
        #expect(registrar.registered == Self.candidates[1])
        #expect(harness.titles.contains { $0.contains("is already in use") })
        #expect(shown == Self.candidates[1])
    }

    @Test func nothingIsRegisteredBeforeTheStartOrAfterTheEnd() {
        overlay.renewStopShortcut()
        #expect(registrar.history == [[]])
        overlay.follow()
        overlay.shutDown()
        overlay.renewStopShortcut()
        #expect(registrar.registered == nil)
    }

    /// Read when the prompt appears: it can have waited, and a combination can be free by then.
    @Test(arguments: Fixture.prompts)
    func thePromptsBeforeAgentsActSayThatNoShortcutWorks(_ subject: PromptSubject) throws {
        let panel = PromptPanel(
            names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"])), displays: { [Fixture.display] },
            activeDisplay: { nil }, present: { _ in }, announce: { _ in }, voiceOver: VoiceOverWatch(isOn: false)
        )
        let harness = OverlayHarness(panel: panel)
        func saysIt() throws -> Bool {
            panel.show(subject, id: 1)
            let view = try #require(panel.panel.contentView as? PromptView)
            return view.content.lines.contains { $0.hasPrefix("No shortcut stops agents") && $0.contains("“Stop All Agents”") }
        }
        // Not started yet, so nothing is known.
        #expect(try !saysIt())
        harness.registrar.taken = Set(Self.candidates)
        harness.overlay.follow()
        #expect(try saysIt() == (subject.kind != .action))
        harness.registrar.taken = [Self.candidates[0]]
        #expect(try !saysIt())
        #expect(harness.registrar.registered == Self.candidates[1])
    }

    /// The icon in the menu bar has the status as its text.
    @Test func theMenuBarShowsThatNoShortcutWorksWhileAgentsCanAct() throws {
        func model(_ event: CursorEvent?) -> MenuModel {
            if let event { harness.apply(event) }
            let board = SeatBoard(snapshot: harness.control.truth, traces: SeatTraces())
            return MenuModel(
                board: board, waiting: [], heldBack: [], names: SeatNames(directory: harness.directory, text: Localizer(preferences: ["en"])),
                hotKey: .unavailable)
        }
        let warning = "The stop shortcut does not work. Stop from this menu."
        #expect(model(nil).status.symbol == .noShortcut)
        #expect(model(nil).status.detail == warning)
        #expect(model(.stopped(epoch: 1)).status.symbol == .stopped)
        #expect(model(.resumed).status.symbol == .noShortcut)

        registrar.taken = Set(Self.candidates)
        overlay.follow()
        harness.showEngine()
        #expect(overlay.menu.menu.items[0].subtitle == warning)
        registrar.taken = [Self.candidates[0]]
        overlay.renewStopShortcut()
        #expect(overlay.menu.menu.items[0].subtitle == "No agent is connected.")
    }
}
