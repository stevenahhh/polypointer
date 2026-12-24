import AppKit
import SeatCore
import Testing
@testable import OverlayUI
@testable import PolypointerApp

/// Sleep, a locked screen and another user stop the agents until the person resumes them.
@MainActor
@Suite struct SessionTests {
    nonisolated static let causes: [(StopCause, String, String)] = [
        (.macSlept, "mac_went_to_sleep", "Stopped because the Mac"), (.screenLocked, "screen_locked", "Stopped because the screen"),
        (.otherUser, "other_user_active", "Stopped because another user"),
    ]

    private static func app(_ backend: any InputBackend) throws -> TestApp {
        try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]))
    }

    /// The input is released when the handler returns, because the Mac sleeps then.
    @Test(arguments: causes)
    func theNewsStopsTheAgentsUntilThePersonResumes(_ cause: StopCause, _ reason: String, _ title: String) async throws {
        let backend = HoldingBackend(), app = try Self.app(backend)
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        async let receipt = agent.click()
        try await eventually("input is held") { backend.posted == 1 }
        app.report(cause)
        if cause == .macSlept { #expect(backend.released == 1) }
        let stopped = try await receipt
        #expect(stopped.outcome == "stopped" && stopped.reason == reason)
        try await eventually("the menu says why") { app.overlay.menuItems[0].title.hasPrefix(title) }

        // Nothing is wrong any more, as after unlocking, and still nobody acts.
        #expect(try await agent.click().reason == reason)
        #expect(await app.leases() == [Desk.first])
        #expect(backend.posted == 1)
        try await app.resume()
        async let next = agent.click()
        try await eventually("the agent acts again") { backend.posted == 2 }
        app.composition.stopAll()
        #expect(try await next.reason == "stopped_by_person")
        await app.stop()
    }

    @Test(arguments: causes)
    func anAppThatStartsMeanwhileStartsStopped(_ cause: StopCause, _ reason: String, _ title: String) async throws {
        let backend = FakeBackend(), app = try Self.app(backend)
        app.sessionStop.set(cause)
        app.beforeServer = { [host = app.host] in #expect(await host.snapshot().stopCause == cause) }
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        #expect(try await agent.click().reason == reason)
        #expect(app.overlay.menuItems[0].title.hasPrefix(title))
        #expect(backend.performed.isEmpty)
        await app.stop()
    }

    /// No news came. A dark wake is a sleep that nobody reported.
    @Test(arguments: causes)
    func anActionFindsOutByItself(_ cause: StopCause, _ reason: String, _ title: String) async throws {
        let backend = FakeBackend(), app = try Self.app(backend)
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        if cause == .macSlept { app.timeAsleep.set(.seconds(3600)) } else { app.sessionStop.set(cause) }
        #expect(try await agent.click().reason == reason)
        #expect(backend.performed.isEmpty)
        try await eventually("the menu says why") { app.overlay.menuItems[0].title.hasPrefix(title) }
        app.sessionStop.set(nil)
        #expect(try await agent.click().reason == reason)
        try await app.resume()
        #expect(try await agent.click().outcome == "done")
        await app.stop()
    }

    /// These notifications stay inside this process. That of a locked screen would reach every app, so
    /// only a real lock can show that it arrives.
    @Test func theSystemsNotificationsArriveWithTheirCause() {
        let seen = Shared<[StopCause]>([])
        let observer = SessionEdge.live.observe { seen.set(seen.value + [$0]) }
        let center = NSWorkspace.shared.notificationCenter
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        #expect(seen.value == [.macSlept, .otherUser])
        withExtendedLifetime(observer) {}
        #expect(SessionEdge.live.timeAsleep() >= .zero)
    }
}
