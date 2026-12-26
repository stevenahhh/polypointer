import AppKit
import SeatCore
import Testing
@testable import OverlayUI

/// The rows about apps that want to connect.
@MainActor
struct MenuAppsTests {
    private let harness = OverlayHarness()
    private var overlay: SeatOverlay { harness.overlay }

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
        let menu = try #require(overlay.menu.menu.items[0].menu)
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
        #expect(overlay.menu.menu.items[start + 1].subtitle == "\u{2068}Tool Apple\u{2069}, \u{2068}/tmp/tool\u{2069}")
        #expect(overlay.menu.menu.items[start + 2].subtitle == "\u{2068}Terminal\u{2069}, \u{2068}/bin/zsh\u{2069}")
        #expect(!harness.titles.contains(Self.chosenNote) && !harness.titles.contains(Self.moreNote))
        harness.press(start + 1)
        close(menu)

        menu = try openMenu()
        #expect(harness.titles.contains(Self.chosenNote))
        #expect(overlay.menu.menu.items[start + 1].state == .on && !overlay.menu.menu.items[start + 1].isEnabled)
        #expect(overlay.menu.menu.items[start + 2].state == .off && overlay.menu.menu.items[start + 2].isEnabled)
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
        func rows() -> [String?] { overlay.menu.menu.items[(start + 1)...(start + 4)].map(\.subtitle) }
        let before = rows()
        // It never had a prompt, so it goes to the top of the list, and everything above can change.
        #expect(try await connect(Fixture.app(.unproven, name: "New")) == .onHold)
        harness.apply(.inputStuck(Fixture.window, unreleased: [.cdp]))
        harness.apply(.opened(Fixture.seat(0)))
        #expect(rows() == before)
        #expect(harness.titles.contains(Self.moreNote))
        close(menu)

        _ = try openMenu()
        #expect(rows().first == "\u{2068}New\u{2069}")
        #expect(harness.titles.firstIndex(of: Self.heldNote) == start)
    }
}
