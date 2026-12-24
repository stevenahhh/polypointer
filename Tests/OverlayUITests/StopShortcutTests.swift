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
        #expect(try pressInMenu(kVK_Escape, [.maskControl, .maskAlternate, .maskCommand]))
        registrar.press()
        #expect(harness.control.calls == ["stop", "stop"])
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
        #expect(try pressInMenu(kVK_Delete, [.maskControl, .maskAlternate, .maskCommand]))
        #expect(try !pressInMenu(kVK_Escape, [.maskControl, .maskAlternate, .maskCommand]))
    }

    @Test func nothingIsRegisteredBeforeTheStartOrAfterTheEnd() {
        overlay.renewStopShortcut()
        #expect(registrar.history == [[]])
        overlay.follow()
        overlay.shutDown()
        overlay.renewStopShortcut()
        #expect(registrar.registered == nil)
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
        overlay.renewStopShortcut()
        #expect(harness.titles[0] == "Agents can act")
    }
}
