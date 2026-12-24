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
        func warnings() -> Int { app.overlay.menuItems.count { $0.image != nil } }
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
