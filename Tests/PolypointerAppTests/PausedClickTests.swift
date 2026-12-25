import AppKit
import Testing
@testable import EventDriver
@testable import OverlayUI
@testable import PolypointerApp

/// The driver for events pauses an app, and only the person lets agents click there again.
@MainActor
@Suite struct PausedClickTests {
    @Test func thePersonLetsAgentsClickAgainInTheAppTheyChose() async throws {
        let memory = EventMemory(), app = try TestApp(drivers: Drivers(pauses: memory))
        try await app.start()
        // From here on the windows and their apps are known.
        _ = try await app.agent(leasing: Desk.first)
        for identifier in ["com.example.gone", "com.example.editor"] { memory.pause(identifier) }
        app.overlay.refresh()
        let rows = app.overlay.menuItems.filter { $0.identifier == MenuPart.pausedApp }
        #expect(rows.map { $0.subtitle?.hasPrefix("\u{2068}App\u{2069}.") } == [true, false])
        #expect(rows.last?.subtitle?.hasPrefix("\u{2068}com.example.gone\u{2069}.") == true)

        let row = try #require(rows.first)
        _ = row.target?.perform(row.action, with: row)
        #expect(try await app.answer(.approve) == .pausedApp(PausedApp(identifier: "com.example.editor", name: "App")))
        try await eventually("agents may click there again") { memory.pausedApps == ["com.example.gone"] }
        await app.stop()
    }
}
