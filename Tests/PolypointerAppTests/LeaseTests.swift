import Dispatch
import SeatCore
import SeatEngine
import Synchronization
import Testing
@testable import OverlayUI
@testable import PolypointerApp
@testable import SystemKit

/// What the catalog reports reaches the engine.
@MainActor
@Suite struct LeaseTests {
    @Test func serverAndEngineProtectTheSameApps() async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try await app.agent()
        let listed = try #require(try await agent.call("windows_list")["windows"] as? [[String: Any]])
        #expect(listed.compactMap { $0["window_id"] as? Int }.sorted() == [1, 2, 9])
        #expect(try await agent.call("window_lease", ["window_id": 3])["error"] as? String == "window_gone")

        let seat = try #require(await app.host.snapshot().seats.first).id
        await #expect(throws: LeaseError.denied) {
            try await app.host.engine.lease(LeaseCandidate(window: Desk.passwords, bundleIdentifier: "com.apple.keychainaccess"), for: seat)
        }
        await app.stop()
    }

    /// The edge does not hide the password app, which stays hidden all the same.
    @Test func aWindowThatTheEdgeHidesDoesNotExistForAgents() async throws {
        let app = try TestApp(hiding: [Desk.second])
        try await app.start()
        let agent = try await app.agent()
        let listed = try #require(try await agent.call("windows_list")["windows"] as? [[String: Any]])
        #expect(listed.compactMap { $0["window_id"] as? Int }.sorted() == [1, 9])
        for hidden in [Desk.second, Desk.passwords] {
            let answer = try await agent.call("window_lease", ["window_id": Int(hidden.windowID)])
            #expect(answer["error"] as? String == "window_gone")
        }
        #expect(await app.leases().isEmpty)
        await app.stop()
    }

    @Test func theWindowsOfPolypointerItselfCannotBeListedLeasedReadOrPressed() async throws {
        let app = try TestApp()
        app.server.set(Desk.windows(firstApp: "local.polypointer.app"))
        try await app.start()
        let agent = try await app.agent()
        let listed = try #require(try await agent.call("windows_list")["windows"] as? [[String: Any]])
        #expect(!listed.compactMap { $0["window_id"] as? Int }.contains(Int(Desk.first.windowID)))
        #expect(try await agent.call("window_lease", ["window_id": Int(Desk.first.windowID)])["error"] as? String == "window_gone")
        let seat = try #require(await app.host.snapshot().seats.first).id
        await #expect(throws: LeaseError.denied) {
            try await app.host.engine.lease(LeaseCandidate(window: Desk.first, bundleIdentifier: "local.polypointer.app"), for: seat)
        }
        #expect(try await agent.call("observe")["error"] != nil)
        let pressed = try await agent.call("click", ["target": ["element": "e1"]])
        #expect(pressed["outcome"] as? String != "done", "\(pressed)")
        #expect(await app.leases().isEmpty)
        await app.stop()
    }

    /// Nobody lists the windows here, so only the watch can have told.
    @Test func aLeasedWindowIsWatchedAndItsCloseEndsTheLease() async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the window is watched") { app.accessibility.isWatching(Desk.shownFirst) }
        app.server.set(Desk.others)
        app.accessibility.show([Desk.shownSecond], pid: Desk.first.pid)
        app.accessibility.destroy(Desk.shownFirst)
        try await eventually("the lease ended") { await app.leases().isEmpty }
        #expect(try await agent.call("observe")["error"] as? String == "lease_lost")
        await app.stop()
    }

    /// The window is still listed, but the app does not show it any more.
    @Test func aWindowThatCannotBeWatchedAgainLosesItsLease() async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the window is watched") { app.accessibility.isWatching(Desk.shownFirst) }
        app.accessibility.show([Desk.shownSecond], pid: Desk.first.pid)
        app.accessibility.destroy(Desk.shownFirst)
        try await eventually("the lease ended") { await app.leases().isEmpty }
        withExtendedLifetime(agent) {}
        await app.stop()
    }

    /// A browser driver lets go of the page then, so the input there has to be released before.
    @Test func theDriversHearOfAVacatedWindowAfterItsInputWasReleased() async throws {
        let vacated = Shared<[WindowRef]>([]), toldBeforeRelease = Shared(false)
        let backend = HoldingBackend(onRelease: { if !vacated.value.isEmpty { toldBeforeRelease.set(true) } })
        var drivers = Drivers(backends: [backend], readers: [HarmlessReader()])
        drivers.windowVacated = { vacated.set(vacated.value + [$0]) }
        let app = try TestApp(drivers: drivers)
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        try await eventually("the window is watched") { app.accessibility.isWatching(Desk.shownFirst) }
        async let receipt = agent.click()
        try await eventually("input is held") { backend.posted == 1 }
        // The window closes under the action, whose input can be released only after that.
        app.server.set(Desk.others)
        app.accessibility.show([Desk.shownSecond], pid: Desk.first.pid)
        app.accessibility.destroy(Desk.shownFirst)
        try await eventually("the driver was told") { vacated.value == [Desk.first] }
        #expect(backend.released > 0 && !toldBeforeRelease.value)
        #expect(try await receipt.reason == "window_gone")
        await app.stop()
    }

    /// The person's answer to the first agent holds for the others.
    private func another(in app: TestApp) async throws -> Agent {
        let agent = try Agent(path: app.socket)
        try #require(try await agent.initialize() == nil)
        return agent
    }

    private func another(leasing window: WindowRef, in app: TestApp) async throws -> Agent {
        let agent = try await another(in: app)
        let answer = try await agent.call("window_lease", ["window_id": Int(window.windowID)])
        try #require(answer["leased_window_id"] as? Int == Int(window.windowID))
        return agent
    }

    /// The app hid the window and shows it again.
    @Test func aWindowThatItsAppKeptIsRefusedUntilTheOldReleaseReturns() async throws {
        let isHeld = Shared(false), free = Shared(false)
        let backend = FakeBackend(onRelease: {
            isHeld.set(true)
            while !free.value { await Task.yield() }
        })
        defer { free.set(true) }
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]))
        try await app.start()
        let first = try await app.agent(leasing: Desk.first)
        first.leave()
        try await eventually("the release runs") { isHeld.value }
        await app.host.engine.windowClosed(Desk.first)
        let second = try await another(in: app), arguments = ["window_id": Int(Desk.first.windowID)]
        #expect(try await second.call("window_lease", arguments)["error"] as? String == "input_not_released")
        free.set(true)
        try await eventually("the release returned") { await app.host.snapshot().leaving.isEmpty }
        #expect(try await second.call("window_lease", arguments)["leased_window_id"] as? Int == Int(Desk.first.windowID))
        await app.stop()
    }

    /// The agent acted only in the first window.
    @Test func anAgentCanGoBackToAWindowThatItOnlyLeased() async throws {
        let free = Shared(false)
        let backend = HoldingBackend(onRelease: { while !free.value { await Task.yield() } })
        defer { free.set(true) }
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        func lease(_ window: WindowRef) async throws -> String? {
            try await agent.call("window_lease", ["window_id": Int(window.windowID)])["error"] as? String
        }
        try await eventually("the focus is known") { await app.isFocusKnown() }
        async let receipt = agent.click()
        try await eventually("input is held") { backend.posted == 1 }
        await app.host.engine.windowClosed(Desk.first)
        try await eventually("the action ended without its release") {
            app.clock.expire(upTo: EngineLimits().releaseTimeout)
            return await app.host.snapshot().seats.allSatisfy { $0.runningAction == nil }
        }
        #expect(try await receipt.reason == "window_gone")
        for window in [Desk.second, Desk.person, Desk.second] { #expect(try await lease(window) == nil) }
        #expect(try await lease(Desk.first) == "input_not_released")
        free.set(true)
        await app.stop()
    }

    /// The window is gone, and a new one has its number, so the second agent gets it while the first release runs.
    @Test func theDriversHearOfAWindowThatWasLeasedAgainAfterItsLastRelease() async throws {
        let vacated = Shared<[WindowRef]>([]), begun = Shared(0), returns = Shared(0)
        let backend = FakeBackend(onRelease: {
            let number = begun.value + 1
            begun.set(number)
            while number <= 2, returns.value < number { await Task.yield() }
        })
        defer { returns.set(2) }
        var drivers = Drivers(backends: [backend], readers: [HarmlessReader()])
        drivers.windowVacated = { vacated.set(vacated.value + [$0]) }
        let app = try TestApp(drivers: drivers)
        try await app.start()
        let first = try await app.agent(leasing: Desk.first)
        first.leave()
        try await eventually("the first release runs") { begun.value == 1 }
        let second = try await another(in: app)
        app.server.set(Desk.others)
        _ = try await second.call("windows_list")
        app.server.set(Desk.windows())
        await app.host.engine.windowClosed(Desk.first)
        let answer = try await second.call("window_lease", ["window_id": Int(Desk.first.windowID)])
        #expect(answer["leased_window_id"] as? Int == Int(Desk.first.windowID))
        second.leave()
        try await eventually("the second release runs") { begun.value == 2 }

        let events = app.host.engine.cursorEvents(), isTold = Shared(false)
        let listener = Task {
            for await update in events { if case .vacated = update.event { isTold.set(true) } }
        }
        defer { listener.cancel() }
        returns.set(1)
        try await eventually("the first release was told") { isTold.value }
        let third = try await another(leasing: Desk.second, in: app)
        third.leave()
        try await eventually("later events were read") { vacated.value.contains(Desk.second) }
        #expect(vacated.value == [Desk.second])
        returns.set(2)
        try await eventually("the driver was told") { vacated.value == [Desk.second, Desk.first] }
        await app.stop()
    }

    /// The stream drops its oldest events when nobody reads for a while. A window whose release still runs is
    /// not reported early because of that.
    @Test func lostEventsDoNotReportAWindowEarly() async throws {
        let vacated = Shared<[WindowRef]>([]), goOn = DispatchSemaphore(value: 0)
        let holds = Shared(false), isHeld = Shared(false), free = Shared(false)
        let backend = FakeBackend(onRelease: {
            guard holds.value else { return }
            isHeld.set(true)
            while !free.value { await Task.yield() }
        })
        var drivers = Drivers(backends: [backend], readers: [HarmlessReader()])
        drivers.windowVacated = { window in
            vacated.set(vacated.value + [window])
            if window == Desk.first { goOn.wait() }
        }
        let app = try TestApp(drivers: drivers)
        try await app.start()
        let first = try await app.agent(leasing: Desk.first), second = try await another(leasing: Desk.second, in: app)
        first.leave()
        try await eventually("the reader of the events is held up") { vacated.value == [Desk.first] }
        holds.set(true)
        second.leave()
        try await eventually("the release runs") { isHeld.value }
        holds.set(false)
        for _ in 0..<200 {
            await app.host.stopAll()
            await app.host.resume()
        }
        for _ in 0..<2 { goOn.signal() }
        let third = try await another(leasing: Desk.first, in: app)
        third.leave()
        try await eventually("later events were read") { vacated.value.filter { $0 == Desk.first }.count == 2 }
        #expect(!vacated.value.contains(Desk.second))
        free.set(true)
        try await eventually("the driver was told") { vacated.value.last == Desk.second }
        await app.stop()
    }

    /// The person selects another tab, and the app gives up the element of the leased one.
    @Test func aLeasedTabKeepsItsLeaseWhileAnotherOneIsSelected() async throws {
        let backend = FakeBackend()
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]))
        app.selectTab(Desk.first)
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the window is watched") { app.accessibility.isWatching(Desk.shownFirst) }
        try await eventually("the focus is known") { await app.isFocusKnown() }
        app.selectTab(Desk.second)
        app.accessibility.destroy(Desk.shownFirst)
        try await eventually("the watch was given up") {
            app.rememberedTabs == [Desk.first]
        }
        let click: [String: Any] = ["target": ["element": "e1"]]
        #expect(try await agent.call("click", click)["reason"] as? String == "tab_not_selected")
        #expect(await app.leases() == [Desk.first])
        app.selectTab(Desk.first)
        #expect(try await agent.call("click", click)["outcome"] as? String == "done")
        try await eventually("the window is watched again") { app.accessibility.isWatching(Desk.shownFirst) }
        #expect(backend.performed == [Desk.first])
        await app.stop()
    }

    /// The tab was leased while hidden, and the person selects it. With equal titles it cannot be told from
    /// the other one, and with different ones the app may still show the other.
    @Test(arguments: ["A", "B"])
    func aLeasedTabKeepsItsLeaseWhenItIsSelected(titleOfSecond: String) async throws {
        let app = try TestApp()
        let agent = try await leaseHiddenTab(app, titleOfSecond)
        try await failToWatchSelectedTab(app, agent, titleOfSecond)
        #expect(await app.leases() == [Desk.first])

        app.selectTab(Desk.first, titleOfSecond: "B")
        _ = try await agent.call("windows_list")
        try await eventually("the window is watched") { app.accessibility.isWatching(Desk.shownFirst) }
        #expect(await app.leases() == [Desk.first])
        await app.stop()
    }

    @Test(arguments: [false, true])
    func aRememberedTabThatClosesEndsTheLease(afterAFailedWatch: Bool) async throws {
        let app = try TestApp()
        let agent = try await leaseHiddenTab(app, "B")
        if afterAFailedWatch { try await failToWatchSelectedTab(app, agent, "B") }
        app.server.set(Desk.tabs(selected: Desk.second).filter { $0.window != Desk.first })
        _ = try await agent.call("windows_list")
        try await eventually("the lease ended") { await app.leases().isEmpty }
        #expect(app.rememberedTabs.isEmpty)
        #expect(try await agent.call("observe")["error"] as? String == "lease_lost")
        await app.stop()
    }

    private func leaseHiddenTab(_ app: TestApp, _ titleOfSecond: String) async throws -> Agent {
        app.selectTab(Desk.second, titleOfSecond: titleOfSecond)
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the tab is remembered") { app.rememberedTabs == [Desk.first] }
        return agent
    }

    /// The list takes the tab out of the remembered ones before it is answered, so what is waited for
    /// comes after the new watch.
    private func failToWatchSelectedTab(_ app: TestApp, _ agent: Agent, _ titleOfSecond: String) async throws {
        app.selectTab(Desk.first, titleOfSecond: titleOfSecond, appIsLate: titleOfSecond != "A")
        _ = try await agent.call("windows_list")
        try await eventually("the watch failed") {
            let hasEnded = await app.leases().isEmpty
            return hasEnded || app.rememberedTabs == [Desk.first]
        }
        #expect(!app.accessibility.isWatching(Desk.shownFirst))
    }

    @Test(arguments: ["com.apple.keychainaccess", nil] as [String?])
    func anAppThatTurnsIntoAProtectedOneLosesItsLease(_ identifier: String?) async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the look after leasing is over") { app.accessibility.isWatching(Desk.shownFirst) }
        app.server.set(Desk.windows(firstApp: identifier))
        _ = try await agent.call("windows_list")
        try await eventually("the lease ended") { await app.leases().isEmpty }
        await app.stop()
    }

    /// The agent sends nothing after the lease, so only the second look can have noticed.
    @Test func theAppIsLookedAtAgainAfterLeasing() async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try await app.agent()
        app.server.setAfterNextListing(Desk.windows(firstApp: "com.apple.keychainaccess"))
        let answer = try await agent.call("window_lease", ["window_id": 1])
        #expect(answer["leased_window_id"] as? Int == 1)
        try await eventually("the lease ended") { await app.leases().isEmpty }
        await app.stop()
    }

    /// The first agent can lease in the moment the server opens.
    @Test func leasesAreLookedAfterBeforeTheServerOpens() async throws {
        let app = try TestApp()
        let ended = Shared<Bool?>(nil), limit = ContinuousClock.now + .seconds(10)
        app.beforeServer = { [host = app.host, server = app.server] in
            guard let seat = try? await host.engine.openSeat() else { return }
            server.set(Desk.windows(firstApp: "com.apple.keychainaccess"))
            try? await host.engine.lease(LeaseCandidate(window: Desk.first, bundleIdentifier: "com.example.editor"), for: seat)
            while await host.engine.leasedWindow(for: seat) != nil, ContinuousClock.now < limit { await Task.yield() }
            ended.set(await host.engine.leasedWindow(for: seat) == nil)
        }
        try await app.start()
        #expect(ended.value == true)
        await app.stop()
    }

    @Test func aLeaseWithNothingWrongStays() async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the look after leasing is over") { app.accessibility.isWatching(Desk.shownFirst) }
        for _ in 0..<5 { _ = try await agent.call("windows_list") }
        #expect(await app.leases() == [Desk.first])
        await app.stop()
    }

    /// The end of stuck input has no event, so the overlay has to be told.
    @Test func theMenuForgetsStuckInputWhenItsWindowCloses() async throws {
        let isHanging = Mutex(true)
        let backend = FakeBackend(onRelease: { while isHanging.withLock({ $0 }) { await Task.yield() } })
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [FakeReader()]))
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the window is watched") { app.accessibility.isWatching(Desk.shownFirst) }
        func warnings() -> Int { app.overlay.menu.menu.items.count { $0.identifier == MenuPart.stuckInput } }
        #expect(warnings() == 0)
        agent.leave()
        try await eventually("the input is stuck") {
            app.clock.expire(upTo: .seconds(2))
            return await !app.host.snapshot().stuckInput.isEmpty
        }
        try await eventually("the menu shows it") { warnings() == 1 }
        app.server.set(Desk.others)
        app.accessibility.show([Desk.shownSecond], pid: Desk.first.pid)
        app.accessibility.destroy(Desk.shownFirst)
        try await eventually("the menu forgot it") { warnings() == 0 }
        isHanging.withLock { $0 = false }
        await app.stop()
    }
}
