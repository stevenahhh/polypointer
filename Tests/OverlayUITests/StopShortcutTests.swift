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

    init() {
        // A menu sends its actions through it. Nothing is shown.
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    /// What an open menu does with a key. The event is made and never posted.
    private func pressInMenu(_ code: Int, _ flags: CGEventFlags) throws -> Bool {
        let key = try #require(CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: CGKeyCode(code), keyDown: true))
        key.flags = flags
        return try #require(overlay.menuItems[0].menu).performKeyEquivalent(with: #require(NSEvent(cgEvent: key)))
    }

    @Test(arguments: [
        (0, kVK_Escape, [.maskControl, .maskAlternate, .maskCommand]), (1, kVK_Delete, [.maskControl, .maskAlternate, .maskCommand]),
        (2, kVK_Escape, [.maskControl, .maskShift, .maskCommand]),
    ] as [(Int, Int, CGEventFlags)])
    func theOpenMenuHearsTheRegisteredShortcutAndNoOtherKey(_ place: Int, _ code: Int, _ flags: CGEventFlags) throws {
        registrar.taken = Set(Self.candidates.prefix(place))
        overlay.follow()
        #expect(registrar.registered == Self.candidates[place])
        #expect(try !pressInMenu(code, []))
        #expect(try !pressInMenu(code, .maskCommand))
        #expect(harness.control.calls.isEmpty)
        #expect(try pressInMenu(code, flags))
        // In force when the menu has handled the key, and harmless when the global one arrives as well.
        #expect(harness.control.calls == ["stop"])
        registrar.press()
        #expect(harness.control.calls == ["stop", "stop"])
    }

    @Test func theMenuNamesNoShortcutThatIsNotRegistered() throws {
        registrar.taken = Set(Self.candidates)
        overlay.follow()
        #expect(overlay.menuItems[1].keyEquivalent.isEmpty)
        #expect(try !pressInMenu(kVK_Escape, [.maskControl, .maskAlternate, .maskCommand]))
        #expect(harness.control.calls.isEmpty)
    }

    enum Look: CaseIterable { case menuOpens, personIsBack }

    private func look(_ look: Look) throws {
        switch look {
        case .menuOpens:
            let menu = try #require(overlay.menuItems[0].menu)
            menu.delegate?.menuNeedsUpdate?(menu)
        case .personIsBack: overlay.checkStopShortcut()
        }
    }

    @Test(arguments: Look.allCases) func theWantedShortcutIsTakenOnceItIsFreeAndNeverWithoutOne(_ look: Look) throws {
        registrar.taken = [Self.candidates[0]]
        overlay.follow()
        try self.look(look)
        #expect(registrar.history == [[], [Self.candidates[1]]])
        registrar.taken = []
        try self.look(look)
        #expect(registrar.history.dropFirst(2) == [[Self.candidates[1], Self.candidates[0]], [Self.candidates[0]]])
        #expect(!harness.titles.contains { $0.contains("is already in use") })
        #expect(try pressInMenu(kVK_Escape, [.maskControl, .maskAlternate, .maskCommand]))
        registrar.press()
        #expect(harness.control.calls == ["stop", "stop"])
    }

    @Test(arguments: Look.allCases) func aLostShortcutIsReplacedAndReported(_ look: Look) throws {
        overlay.follow()
        registrar.taken = [Self.candidates[0]]
        try self.look(look)
        #expect(registrar.registered == Self.candidates[1])
        #expect(harness.titles.contains { $0.contains("is already in use") })
        #expect(try pressInMenu(kVK_Delete, [.maskControl, .maskAlternate, .maskCommand]))
        #expect(try !pressInMenu(kVK_Escape, [.maskControl, .maskAlternate, .maskCommand]))
    }

    @Test func nothingIsRegisteredBeforeTheStartOrAfterTheEnd() {
        overlay.checkStopShortcut()
        #expect(registrar.history == [[]])
        overlay.follow()
        overlay.shutDown()
        overlay.checkStopShortcut()
        #expect(registrar.registered == nil)
    }

    /// Read when the prompt appears: it can have waited, and a combination can be free by then.
    @Test(arguments: [PromptSubject.newApp(Fixture.app(.unproven)), .resume, .action(Fixture.request)])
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
        #expect(model(nil).symbol == .noShortcut)
        #expect(model(nil).status == "Agents can act, but the stop shortcut does not work")
        #expect(model(.stopped(epoch: 1)).symbol == .stopped)
        #expect(model(.resumed).symbol == .noShortcut)

        registrar.taken = Set(Self.candidates)
        overlay.follow()
        harness.showEngine()
        #expect(harness.titles[0] == "Agents can act, but the stop shortcut does not work")
        registrar.taken = [Self.candidates[0]]
        overlay.checkStopShortcut()
        #expect(harness.titles[0] == "Agents can act")
    }
}
