import AppKit
import SeatCore
import Testing
@testable import OverlayUI
@testable import PolypointerApp

/// Sleep, a locked screen and another user stop the agents until the person resumes them.
@MainActor
@Suite struct SessionTests {
    nonisolated static let causes: [(StopCause, String, String)] = [
        (.macSlept, "mac_went_to_sleep", "The Mac went to sleep."), (.screenLocked, "screen_locked", "The screen was locked."),
        (.otherUser, "other_user_active", "Another user took over."),
        (.screenLockUnknown, "screen_lock_unknown", "Polypointer cannot tell whether the screen is locked."),
    ]

    private static func app(_ backend: any InputBackend) throws -> TestApp {
        try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]))
    }

    /// The input is released when the handler returns, because the Mac sleeps then.
    @Test(arguments: causes + [(.notResponding, "polypointer_not_responding", "Polypointer did not respond.")])
    func theNewsStopsTheAgentsUntilThePersonResumes(_ cause: StopCause, _ reason: String, _ why: String) async throws {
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
        try await eventually("the menu says why") { app.overlay.menu.menu.items[0].subtitle?.hasPrefix(why) == true }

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
    func anAppThatStartsMeanwhileStartsStopped(_ cause: StopCause, _ reason: String, _ why: String) async throws {
        let backend = FakeBackend(), app = try Self.app(backend)
        app.sessionStop.set(cause)
        app.beforeServer = { [host = app.host] in #expect(await host.snapshot().stopCause == cause) }
        try await app.start()
        let agent = try await app.agent()
        #expect(try await agent.call("window_lease", ["window_id": Int(Desk.first.windowID)])["reason"] as? String == reason)
        #expect(try await agent.click().reason == reason)
        #expect(app.overlay.menu.menu.items[0].subtitle?.hasPrefix(why) == true)
        #expect(backend.performed.isEmpty)
        await app.stop()
    }

    /// No news came. A dark wake is a sleep that nobody reported.
    @Test(arguments: causes)
    func anActionFindsOutByItself(_ cause: StopCause, _ reason: String, _ why: String) async throws {
        let backend = FakeBackend(), app = try Self.app(backend)
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        if cause == .macSlept { app.timeAsleep.set(.seconds(3600)) } else { app.sessionStop.set(cause) }
        #expect(try await agent.click().reason == reason)
        #expect(backend.performed.isEmpty)
        try await eventually("the menu says why") { app.overlay.menu.menu.items[0].subtitle?.hasPrefix(why) == true }
        // Resuming does not help while it lasts, and the menu does not claim it.
        if cause != .macSlept {
            try await app.resume()
            #expect(await app.host.snapshot().stopCause == cause)
        }
        app.sessionStop.set(nil)
        #expect(try await agent.click().reason == reason)
        try await app.resume()
        #expect(try await agent.click().outcome == "done")
        await app.stop()
    }

    /// Only an explicit no counts as not locked. The key of the session is absent while it is not.
    @Test(arguments: [
        (true, nil, .no, nil), (true, false, .no, nil),
        (true, nil, .yes, .screenLocked), (true, true, .no, .screenLocked), (true, true, .absent, .screenLocked),
        (true, nil, .absent, .screenLockUnknown), (true, false, .absent, .screenLockUnknown),
        (true, nil, .number, .screenLockUnknown), (true, nil, .text, .screenLockUnknown), (true, "yes", .no, .screenLockUnknown),
        (false, nil, .no, .otherUser), (nil, nil, .no, .otherUser),
    ] as [(Bool?, (any Sendable)?, Lock, StopCause?)])
    func whateverIsNotACertainNoStopsTheAgents(_ isAtScreen: Bool?, _ key: (any Sendable)?, _ lock: Lock, _ cause: StopCause?) {
        var session: [String: Any]?
        if let isAtScreen { session = [kCGSessionOnConsoleKey as String: isAtScreen] }
        if let key { session?["CGSSessionScreenIsLocked"] = key }
        #expect(SessionEdge.stopCause(session: session, consoleLocked: lock.value) == cause)
    }

    @Test func theStopShortcutIsRegisteredAgainWhenThePersonIsBack() async throws {
        let app = try TestApp()
        try await app.start()
        #expect(app.registrar.registrations == 1)
        app.reportThatThePersonIsBack()
        #expect(app.registrar.registrations == 2 && app.registrar.isRegistered)
        await app.stop()
        app.reportThatThePersonIsBack()
        #expect(!app.registrar.isRegistered)
    }

    @Test func whoUnlocksTheScreenIsAskedWhetherTheAgentsMayGoOn() async throws {
        let app = try Self.app(FakeBackend())
        try await app.start()
        // It holds its window as long as it is connected.
        let agent = try await app.agent(leasing: Desk.first)
        app.sessionStop.set(.screenLocked)
        app.report(.screenLocked)
        // The Mac woke up, and the screen is still locked.
        #expect(app.composition.personIsBack() == nil)
        app.sessionStop.set(nil)
        app.reportThatThePersonIsBack()
        #expect(try await app.answer(.approve) == .resume(after: .screenLocked))
        try await eventually("the agents may go on") { await !app.host.snapshot().isStopped }
        withExtendedLifetime(agent) {}
        await app.stop()
    }

    /// What the I/O registry could say.
    enum Lock: Sendable {
        case yes, no, absent, number, text
        var value: Any? {
            switch self {
            case .yes: kCFBooleanTrue
            case .no: kCFBooleanFalse
            case .absent: nil
            case .number: 0 as CFNumber
            case .text: "No" as CFString
            }
        }
    }

    /// These notifications stay inside this process. That of a locked screen would reach every app, so
    /// only a real lock can show that it arrives.
    @Test func theSystemsNotificationsArriveWithTheirCause() {
        let seen = Shared<[StopCause]>([]), returns = Shared(0)
        let observer = SessionEdge.live.observe({ seen.set(seen.value + [$0]) }, { returns.set(returns.value + 1) })
        let center = NSWorkspace.shared.notificationCenter
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        #expect(seen.value == [.macSlept, .otherUser] && returns.value == 0)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        center.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        #expect(seen.value.count == 2 && returns.value == 2)
        withExtendedLifetime(observer) {}
        #expect(SessionEdge.live.timeAsleep() >= .zero)
    }
}
