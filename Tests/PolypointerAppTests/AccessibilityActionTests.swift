import Foundation
import SeatCore
import Testing
@testable import AXDriver
@_spi(EventCase) @testable import EventDriver
@testable import GuardKit
@testable import OverlayUI
@testable import PolypointerApp
@testable import SystemKit

/// An agent works in a window through the server, the engine and the real accessibility driver.
@MainActor
@Suite struct AccessibilityActionTests {
    /// The window has a button, a field, and a table with the same button in each row.
    private static func app() -> FakeAccessibleApp {
        let app = FakeAccessibleApp()
        app.addButton(30, "Search")
        app.add(31, .init(role: "AXTextField", label: "Name", isField: true))
        app.add(40, .init(role: "AXTable"))
        for (row, name) in [(Int32(50), "Invoice"), (60, "Photos")] {
            app.add(row, .init(role: "AXRow"), to: 40)
            app.add(row + 1, .init(role: "AXStaticText", value: .text(name)), to: row)
            app.addButton(row + 2, "Delete", to: row)
        }
        return app
    }

    private static func start(_ window: FakeAccessibleApp) async throws -> (app: TestApp, agent: Agent) {
        let app = try TestApp(connect: { services, clock in
            let driver = window.driver(services, clock)
            return Drivers(backends: [driver], readers: [AccessibilityReader(driver: driver)])
        })
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        return (app, agent)
    }

    private static func refs(_ label: String, _ agent: Agent) async throws -> [String] {
        let elements = try #require(try await agent.call("observe")["elements"] as? [[String: Any]])
        return elements.filter { $0["label"] as? String == label }.compactMap { $0["ref"] as? String }
    }

    @Test func anAgentReadsPressesAndTypesWithoutAskingWhereNothingIsRisky() async throws {
        let window = Self.app(), (app, agent) = try await Self.start(window)
        let search = try #require(try await Self.refs("Search", agent).first)
        let pressed = try await agent.call("click", ["target": ["element": search]])
        #expect(pressed["outcome"] as? String == "done", "\(pressed)")
        #expect(window.pressed == [30])
        let name = try #require(try await Self.refs("Name", agent).first)
        let typed = try await agent.call("type_text", ["text": "hello", "target": ["element": name]])
        #expect(typed["outcome"] as? String == "done", "\(typed)")
        #expect(window.text(of: 31) == "hello")
        #expect(app.surface.current == nil)
        await app.stop()
    }

    @Test(arguments: [true, false]) func thePromptNamesTheRowAndItsApprovalHoldsForItOnly(_ changes: Bool) async throws {
        let window = Self.app(), (app, agent) = try await Self.start(window)
        let delete = try #require(try await Self.refs("Delete", agent).last)
        async let answer = agent.call("click", ["target": ["element": delete]]) as [String: Any]
        try await eventually("the person is asked") { app.surface.current != nil }
        guard case .action(let request) = app.surface.current?.subject else {
            Issue.record("another prompt was shown")
            return
        }
        #expect(request.label == "Delete" && request.surroundings.texts == ["Photos"])
        if changes { window.change(61) { $0.value = .text("Taxes") } }
        _ = try await app.answer(.approve)
        let receipt = try await answer
        #expect(receipt["outcome"] as? String == (changes ? "refused" : "done"), "\(receipt)")
        #expect(window.pressed == (changes ? [] : [62]))
        await app.stop()
    }

    /// Send is rated by the words of the rating. OK asks as well, but nobody knows what it does.
    @Test(arguments: [("Send", "To", ["To: alice@example.com"]), ("OK", "To", ["To"]), ("Send", "PIN", ["PIN"])])
    func theValueOfAFieldIsShownOnlyBesideAButtonThatSends(button: String, label: String, expected: [String]) async throws {
        let window = FakeAccessibleApp()
        window.add(30, .init(role: "AXGroup"))
        window.add(31, .init(role: "AXTextField", label: label, value: .text("alice@example.com"), isField: true), to: 30)
        window.addButton(32, button, to: 30)
        let (app, agent) = try await Self.start(window)
        let ref = try #require(try await Self.refs(button, agent).first)
        async let answer = agent.call("click", ["target": ["element": ref]]) as [String: Any]
        guard case .action(let request) = try await app.answer(.deny) else {
            Issue.record("another prompt was shown")
            return
        }
        #expect(request.surroundings.texts == expected)
        #expect(try await answer["outcome"] as? String == "denied")
        await app.stop()
    }

    /// As the instructions for agents say: it helps to wait and repeat.
    @Test func anAppThatDoesNotAnswerIsNamedAndCanBeTriedAgain() async throws {
        let window = Self.app(), (app, agent) = try await Self.start(window)
        let name = try #require(try await Self.refs("Name", agent).first)
        let type = ["text": "hello", "target": ["element": name]] as [String: Any]
        window.stopAnsweringWhoIsInFront()
        let refused = try await agent.call("type_text", type)
        #expect(refused["outcome"] as? String == "refused" && refused["reason"] as? String == "app_not_responding", "\(refused)")
        #expect(window.text(of: 31) == nil)
        window.answerAgain()
        #expect(try await agent.call("type_text", type)["outcome"] as? String == "done")
        await app.stop()
    }

    /// The app would carry out the button in its main window. As the instructions for agents say, typing goes on.
    @Test func aButtonThatCouldActInAnotherWindowIsRefusedAndTypingIsNot() async throws {
        let window = Self.app(), (app, agent) = try await Self.start(window)
        window.setMain(99)
        let search = try #require(try await Self.refs("Search", agent).first)
        let pressed = try await agent.call("click", ["target": ["element": search]])
        #expect(pressed["outcome"] as? String == "refused" && pressed["reason"] as? String == "command_goes_elsewhere", "\(pressed)")
        #expect(window.pressed.isEmpty && app.surface.current == nil)
        let name = try #require(try await Self.refs("Name", agent).first)
        #expect(try await agent.call("type_text", ["text": "hello", "target": ["element": name]])["outcome"] as? String == "done")
        await app.stop()
    }

    /// Nobody knows what a press sets off in a page that is read through accessibility. Inserting text presses
    /// nothing, so the person is asked and can allow it.
    @Test func inWebContentTextIsInsertedAfterAnApprovalAndNothingIsPressed() async throws {
        let window = FakeAccessibleApp()
        window.add(20, .init(role: "AXWebArea"))
        window.addButton(21, "Search", to: 20)
        window.add(22, .init(role: "AXTextField", label: "Name", isField: true), to: 20)
        let (app, agent) = try await Self.start(window)
        let search = try #require(try await Self.refs("Search", agent).first)
        let pressed = try await agent.call("click", ["target": ["element": search]])
        #expect(pressed["outcome"] as? String == "refused" && pressed["reason"] as? String == "other_control", "\(pressed)")
        #expect(app.surface.current == nil)

        let name = try #require(try await Self.refs("Name", agent).first)
        async let answer = agent.call("type_text", ["text": "hello", "target": ["element": name]]) as [String: Any]
        guard case .action(let request) = try await app.answer(.approve) else {
            Issue.record("another prompt was shown")
            return
        }
        #expect(request.label == "Name")
        let typed = try await answer
        #expect(typed["outcome"] as? String == "done", "\(typed)")
        #expect(window.text(of: 22) == "hello")
        #expect(window.pressed.isEmpty)
        await app.stop()
    }

    @Test func theAppIsConnectedToTheAccessibilityDriver() throws {
        let app = try TestApp(connect: { .included(services: $0, clock: $1) })
        let drivers = Drivers.included(services: app.services, clock: app.clock)
        #expect(drivers.backends.map(\.kind) == [.accessibility])
        #expect(drivers.reader(of: Desk.first) is AccessibilityReader)
        #expect(!app.menuTitles.contains("Agents can only look"))
    }

    private struct Watchdog: HoldReporting {
        struct Watch: HoldWatch { func stop() {} }
        let isAvailable = true
        func willHold(_ input: HeldInput, in sink: InputSink, for limit: Duration) async -> HoldID? { nil }
        func didRelease(_ hold: HoldID) {}
        func letGoSoon(_ hold: HoldID, within limit: Duration) {}
        func whenLost(_ lost: @escaping @Sendable () -> Void) -> any HoldWatch { Watch() }
    }

    /// Accessibility comes first, and its own gate says why the other one is off.
    @Test func eventsAreConnectedOnlyWithTheirPermissionAndAWatchdog() throws {
        let app = try TestApp()
        func kinds(_ clicks: Bool, _ watchdog: (any HoldReporting)?) -> [BackendKind] {
            let accessibility = AccessibilityDriver(services: app.services, clock: app.clock)
            var drivers = Drivers(backends: [accessibility])
            drivers.addEvents(
                EventPermission(clicks: clicks, scrolls: clicks), accessibility, services: app.services, clock: app.clock,
                startWatchdog: { _ in watchdog })
            #expect(drivers.gated == (drivers.backends.count == 2 ? [.otherAppFirstMouseClick] : []))
            #expect((drivers.eventMemory != nil) == (drivers.backends.count == 2))
            return drivers.backends.map(\.kind)
        }
        #expect(kinds(true, Watchdog()) == [.accessibility, .processEvents])
        #expect(kinds(true, nil) == [.accessibility])
        #expect(kinds(false, Watchdog()) == [.accessibility])
    }

    /// However good the report is, because no screen run has shown a release into another process yet.
    @Test func theCompositionOfTheAppTurnsNoEventsOn() throws {
        let app = try TestApp()
        let parts = ["click", "repeatClick", "clickPlaces", "scroll"].map { "\"\($0)\": \"go\"" }.joined(separator: ",")
        let best = CapabilityReport(
            json: Data("{\"X\": {\"other-app-first-mouse-click\": {\"verdict\": \"go\", \"subVerdicts\": {\(parts)}}}}".utf8), osBuild: "X")
        #expect(best[.otherAppFirstMouseClick].sub("clickPlaces") == .go)
        for report in [.bundled(), best] {
            var isStarted = false
            let drivers = Drivers.included(services: app.services, clock: app.clock, report: report, startWatchdog: { _ in
                isStarted = true
                return Watchdog()
            })
            #expect(drivers.backends.map(\.kind) == [.accessibility] && drivers.gated.isEmpty && !isStarted)
        }
    }
}
