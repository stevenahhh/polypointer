import AppKit
import Testing
@testable import OverlayUI
@testable import PolypointerApp

@MainActor
@Suite struct AppMenuItemsTests {
    @Test func theStartAsksForNoPermission() throws {
        let app = try TestApp()
        app.overlay.renewStopShortcut()
        #expect(app.access.requests.isEmpty)
    }

    @Test func theAppsItemsAreInTheMenuAndQuitQuits() async throws {
        let app = try TestApp()
        app.overlay.menu.menu.items.first?.menu.map { $0.delegate?.menuNeedsUpdate?($0) }
        let quit = try #require(app.overlay.menu.menu.items.first { $0.title == "Quit Polypointer" })
        #expect(quit.keyEquivalent == "q" && quit.keyEquivalentModifierMask == .command)
        _ = quit.target?.perform(quit.action, with: quit)
        #expect(app.quits == 1)
    }
}
