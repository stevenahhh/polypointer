import AppKit
import SeatCore
import Testing
@testable import OverlayUI

@MainActor
struct MenuTests {
    private let harness = OverlayHarness()
    private var overlay: SeatOverlay { harness.overlay }
    private let seat = Fixture.seat(0)

    @Test func theMenuSaysWhenTheStateIsUnknown() {
        #expect(harness.titles.first == "Checking whether agents can act")
        #expect(overlay.menuItems[1].isEnabled)
        #expect(!overlay.menuItems[2].isEnabled)
    }

    @Test func theMenuShowsWhatEachSeatDoesAndWhere() {
        #expect(!overlay.menuItems.contains { $0.identifier == MenuPart.agent })
        harness.apply(.opened(seat))
        #expect(harness.details == ["No window yet"])
        harness.apply(.leased(seat, Fixture.window))
        harness.apply(Fixture.acting(seat, nil, .typeText))
        #expect(harness.titles.contains("Agent 1"))
        #expect(harness.details == ["Typing: \u{2068}Editor\u{2069}, \u{2068}Notes\u{2069}"])
        harness.apply(.finished(Fixture.receipt(seat, .uncertain(Observation("sent")))))
        #expect(harness.details.first?.hasPrefix("Result not confirmed") == true)
        #expect(harness.titles.last == "Quit")
    }

    /// The number is the one at the cursor and in a prompt.
    @Test func anAgentStandsInTheMenuAsAtItsCursor() throws {
        harness.directory.names[Fixture.seat(1)] = "Research"
        for slot in 0..<2 { harness.apply(.opened(Fixture.seat(slot))) }
        let rows = overlay.menuItems.filter { $0.identifier == MenuPart.agent }
        #expect(rows.map(\.title) == ["Agent 1", "2 \u{2068}Research\u{2069}"])
        #expect(rows.allSatisfy { $0.isEnabled && $0.action == nil && $0.image != nil })
    }

    @Test(arguments: [
        (.refused(.humanPresent), "Not carried out: you were using this window", true),
        (.stopped(.humanTookFocus, eventsPosted: 1), "Stopped: you began to use this window", true),
        (.stopped(.humanStop, eventsPosted: 1), "Stopped: \u{2068}Editor\u{2069}, \u{2068}Notes\u{2069}", false),
        (.denied(.risk(.risky)), "You did not allow it: \u{2068}Editor\u{2069}, \u{2068}Notes\u{2069}", false),
    ] as [(ActionReceipt.Outcome, String, Bool)])
    func anAgentRowSaysWhyNothingHappened(_ outcome: ActionReceipt.Outcome, _ detail: String, _ hasPlaceApart: Bool) throws {
        harness.apply(.opened(seat))
        harness.apply(.leased(seat, Fixture.window))
        harness.apply(.finished(Fixture.receipt(seat, outcome)))
        let row = try #require(overlay.menuItems.first { $0.identifier == MenuPart.agent })
        #expect(row.subtitle == detail)
        #expect(row.toolTip == (hasPlaceApart ? "\u{2068}Editor\u{2069}, \u{2068}Notes\u{2069}" : nil))
    }

    @Test func theMenuTellsHowToConnectAndMoreSoWhileNobodyIs() throws {
        var opened = 0
        let names = SeatNames(directory: harness.directory, text: Localizer(preferences: ["en"]))
        let menu = StatusMenu(text: names.text, openConnect: { opened += 1 })
        for (isConnected, detail) in [(false, "Add Polypointer to your agent app."), (true, nil)] as [(Bool, String?)] {
            var truth = EngineTruth()
            if isConnected { _ = truth.apply(.opened(seat)) }
            menu.show(MenuModel(board: SeatBoard(snapshot: truth.snapshot), waiting: [], heldBack: [], names: names, hotKey: .off))
            let item = try #require(menu.menu.items.first { $0.title == "How to Connect an Agent\u{2026}" })
            #expect(item.subtitle == detail)
            _ = item.target?.perform(item.action, with: item)
        }
        #expect(opened == 2)
    }

    @Test func aQuestionNobodyAnsweredIsNotCalledADenial() async throws {
        harness.apply(.opened(seat))
        harness.apply(.leased(seat, Fixture.window))
        for (ends, start) in [(PromptChoice?.none, "Not answered in time"), (.deny, "You did not allow it")] {
            let before = harness.prompt.surface.shown.count
            let question = Task { await overlay.prompts.ask(Fixture.request) }
            try await harness.prompt.surface.shown.wait(for: before + 1)
            harness.prompt.settle()
            if let choice = ends { harness.prompt.click(choice) } else { harness.prompt.clock.advance(by: .seconds(61)) }
            #expect(try await within { await question.value } == .denied)
            harness.apply(.finished(Fixture.receipt(seat, .denied(.risk(.risky)))))
            #expect(harness.details.first?.hasPrefix(start) == true)
            try await harness.prompt.pause()
        }
    }

    @Test func anActionThatWaitsForApprovalSaysSo() async throws {
        harness.apply(.opened(seat))
        harness.apply(Fixture.acting(seat, nil))
        #expect(harness.details.first?.hasPrefix("Clicking") == true)
        let request = try await harness.prompt.ask()
        #expect(harness.details == ["Waiting for your answer: \u{2068}Editor\u{2069}, \u{2068}Notes\u{2069}"])
        harness.prompt.settle()
        harness.prompt.click(.approve)
        #expect(harness.details.first?.hasPrefix("Clicking") == true)
        _ = try await within { await request.value }
    }

    private static let heldNote = "Connection Requests on Hold"
    private static let chosenNote = "Now connect again from that app, within 5 minutes."
    private static let moreNote = "More apps are waiting."

    private func connect(_ app: ConnectingApp) async throws -> PromptAnswer {
        try await within { await overlay.prompts.askToConnect(app, within: .seconds(60)) }
    }

    private func deny(_ app: ConnectingApp) async throws {
        try await harness.prompt.pause()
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

    @Test func theMenuListsAnsweredAppsAndOffersOnlyToTakeAnAnswerBack() throws {
        let allowed = AnsweredApp(app: Fixture.app(.apple(identifier: "com.apple.Terminal"), name: "Terminal", path: "/bin/zsh"), isAllowed: true)
        let denied = AnsweredApp(app: Fixture.app(.unproven, name: "Tool\nApple", path: "/tmp/tool"), isAllowed: false)
        var taken: [AnsweredApp] = []
        let names = SeatNames(directory: harness.directory, text: Localizer(preferences: ["en"]))
        let menu = StatusMenu(text: names.text, takeBack: { taken.append($0) })
        func list(_ answered: [AnsweredApp]) -> [NSMenuItem]? {
            menu.show(MenuModel(
                board: SeatBoard(snapshot: harness.control.truth), waiting: [], heldBack: [], names: names, hotKey: .off, answered: answered
            ))
            return menu.menu.items.first { $0.title == "Apps That Asked to Connect" }?.submenu?.items
        }
        #expect(list([]) == nil)
        let items = try #require(list([allowed, denied]))
        #expect(items.map(\.title) == ["Apple", "Stop Allowing", "", "No known developer", "Ask Again Next Time"])
        #expect(items.map(\.state) == [.on, .off, .off, .off, .off])
        #expect(items[0].subtitle == "\u{2068}Terminal\u{2069}, \u{2068}/bin/zsh\u{2069}" && items[3].subtitle?.contains("Tool Apple") == true)
        for item in items where item.action != nil { _ = item.target?.perform(item.action, with: item) }
        #expect(taken == [allowed, denied])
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
                        let menu = StatusMenu(text: names.text)
                        menu.show(model)
                        let parts = menu.menu.items.split(omittingEmptySubsequences: false) { $0.isSeparatorItem }
                        // The notice belongs to the fixed items unless held requests stand between them.
                        let heldParts = held.isEmpty ? 0 : model.notice == nil ? 1 : 2
                        #expect(parts.allSatisfy { !$0.isEmpty }, "\(menu.menu.items.map(\.title))")
                        #expect(parts.count == 2 + heldParts + (stuck.isEmpty ? 0 : 1) + (hasSeat ? 1 : 0), "\(menu.menu.items.map(\.title))")
                    }
                }
            }
        }
    }

    @Test func stopAndResumeNeverChangePlace() {
        let fixed = Array(overlay.menuItems.prefix(3))
        #expect(fixed.map(\.isEnabled) == [true, true, false])
        harness.apply(.opened(seat))
        harness.apply(.inputStuck(Fixture.window, unreleased: [.cdp]))
        harness.apply(.stopped(epoch: 1))
        #expect(Array(overlay.menuItems.prefix(3)) == fixed)
        #expect(fixed.map(\.isEnabled) == [true, true, true])
        harness.apply(.resumed)
        #expect(fixed.map(\.isEnabled) == [true, true, false])
    }

    /// Everything holds at first, then one after the other is over.
    @Test func theFirstRowSaysWhatThePersonHasToKnowMost() {
        let names = SeatNames(directory: harness.directory, text: Localizer(preferences: ["en"]))
        let problem = AppProblem(title: "Agents cannot connect", detail: "Install a signed copy.")
        let states: [(Bool, AppProblem?, Permission, Bool, Bool, StopHotKey.Status, MenuModel.Symbol, String)] = [
            (true, problem, .accessibility, true, true, .unavailable, .problem, "A button or key may be stuck"),
            (false, problem, .accessibility, true, true, .unavailable, .problem, "Agents cannot connect"),
            (false, nil, .accessibility, true, true, .unavailable, .problem, "Agents cannot act"),
            // Agents can act without pictures.
            (false, nil, .screenRecording, true, true, .unavailable, .stopped, "Stopped"),
            (false, nil, .screenRecording, false, true, .unavailable, .waiting, "Waiting for your answer"),
            (false, nil, .screenRecording, false, false, .unavailable, .noShortcut, "Agents can act"),
            (false, nil, .screenRecording, false, false, .off, .running, "Agents can act"),
        ]
        for (isStuck, problem, missing, isStopped, isAsking, hotKey, symbol, title) in states {
            var truth = EngineTruth()
            if isStuck { _ = truth.apply(.inputStuck(Fixture.window, unreleased: [.cdp])) }
            if isStopped { _ = truth.apply(.stopped(epoch: 1)) }
            let status = MenuModel(
                board: SeatBoard(snapshot: truth.snapshot), waiting: [], heldBack: [], names: names, hotKey: hotKey, isAsking: isAsking,
                missing: [missing], problem: problem
            ).status
            #expect(status.symbol == symbol && status.title == title)
            #expect(!status.detail.isEmpty)
        }
    }

    @Test func theFirstRowSaysThatAQuestionWaitsAndHowManyAgentsThereAre() async throws {
        func status() -> [String?] { [overlay.menuItems[0].title, overlay.menuItems[0].subtitle] }
        harness.showEngine()
        #expect(status() == ["Agents can act", "No agent is connected."])
        harness.apply(.opened(seat))
        #expect(status() == ["Agents can act", "1 agent is connected."])
        harness.apply(.opened(Fixture.seat(1)))
        #expect(status() == ["Agents can act", "2 agents are connected."])
        let question = try await harness.prompt.ask()
        #expect(status() == ["Waiting for your answer", "Answer in the prompt on the screen."])
        harness.prompt.settle()
        harness.prompt.click(.deny)
        #expect(status().first == "Agents can act")
        _ = try await within { await question.value }
    }

    /// Right below the fixed items, and not dimmed.
    @Test func aMissingPermissionLeadsToThePermissionsUntilItIsAllowed() throws {
        var opened = 0
        let names = SeatNames(directory: harness.directory, text: Localizer(preferences: ["en"])), access = FakePermissionAccess()
        let menu = StatusMenu(text: names.text, openPermissions: { opened += 1 })
        func warnings() -> [NSMenuItem] {
            menu.show(MenuModel(
                board: SeatBoard(snapshot: harness.control.truth), waiting: [], heldBack: [], names: names, hotKey: .off,
                missing: PermissionCenter(access: access).missing
            ))
            return menu.menu.items.dropFirst(4).prefix { !$0.isSeparatorItem }.filter { $0.image != nil }
        }
        #expect(warnings().map(\.title) == ["Accessibility is not allowed", "Screen & System Audio Recording is not allowed"])
        for item in warnings() {
            #expect(item.isEnabled)
            _ = item.target?.perform(item.action, with: item)
        }
        #expect(opened == 2)
        access.granted = [.accessibility]
        #expect(warnings().map(\.title) == ["Screen & System Audio Recording is not allowed"])
        access.granted = [.accessibility, .screenRecording]
        #expect(warnings().isEmpty)
    }

    @Test func stuckInputNamesItsWindowUntilTheWindowIsGone() {
        harness.apply(.inputStuck(Fixture.window, unreleased: [.cdp]))
        #expect(harness.titles.contains("Close this window"))
        #expect(harness.details.contains { $0.contains("Editor") && $0.contains("Notes") })
        harness.directory.windows = [:]
        overlay.menuItems[0].menu?.update()
        harness.apply(.opened(seat))
        #expect(!harness.titles.contains("Close this window"))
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
        #expect(other.titles.contains("Every combination for the stop shortcut is in use. To stop, choose “Stop All Agents” in this menu."))
    }
}
