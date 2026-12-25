import AppKit
import Testing
@testable import EventDriver
@testable import OverlayUI
@testable import PolypointerApp

/// The driver for events pauses an app, and only the person lets agents click there again.
@MainActor
@Suite struct PausedClickTests {
    @Test func thePersonLetsAgentsClickAgainInTheAppTheyChose() async throws {
        let memory = EventMemory(), app = try TestApp(drivers: Drivers(eventMemory: memory))
        try await app.start()
        memory.pause(EventPause(app: "com.example.editor", appName: "Editor", change: .windowCameForward, cause: .click))
        memory.pause(EventPause(app: "com.example.other", appName: nil, change: .notKnown, cause: .personOrClick))
        app.overlay.refresh()
        let rows = app.overlay.menuItems.filter { $0.identifier == MenuPart.pausedApp }
        #expect(rows.map { $0.subtitle?.prefix { $0 != "\u{2069}" } } == ["\u{2068}Editor", "\u{2068}com.example.other"])

        let row = try #require(rows.first)
        _ = row.target?.perform(row.action, with: row)
        #expect(try await app.answer(.approve) == .pausedApp(
            PausedApp(identifier: "com.example.editor", name: "Editor", change: .windowCameForward, mayBePerson: false)))
        try await eventually("agents may click there again") { memory.pausedApps == ["com.example.other"] }
        await app.stop()
    }

    @Test func whatTheDriverKnowsOfAPauseReachesTheMenu() {
        func shown(_ change: EventPause.Change, _ cause: EventPause.Cause) -> PausedApp {
            PausedApp(EventPause(app: "com.example.editor", appName: "Editor", change: change, cause: cause))
        }
        #expect(EventPause.Change.allCases.map { shown($0, .click).change } == [.appCameForward, .otherAppCameForward, .windowCameForward, .notKnown])
        #expect(EventPause.Cause.allCases.map { shown(.appCameForward, $0).mayBePerson } == [false, true])
    }
}
