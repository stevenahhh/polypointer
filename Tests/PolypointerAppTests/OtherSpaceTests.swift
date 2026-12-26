import SeatCore
import Testing
@testable import PolypointerApp
@testable import SystemKit

/// The person works in a full-screen app: the window server lists the windows of the editor off screen, and the editor names none.
@MainActor
@Suite struct OtherSpaceTests {
    private func showOtherSpace(_ app: TestApp) {
        app.server.set(Desk.windows().map { info in
            guard info.window.pid == Desk.first.pid else { return info }
            return WindowInfo(
                window: info.window, frame: info.frame, title: info.title, layer: info.layer, isOnScreen: false, appName: info.appName,
                bundleIdentifier: info.bundleIdentifier, processStart: info.processStart)
        })
        app.accessibility.show([], pid: Desk.first.pid)
    }

    @Test func aWindowThatNeverWasOnScreenIsLeasedWithTheAdviceToShowItOnce() async throws {
        let app = try TestApp()
        try await app.start()
        showOtherSpace(app)
        let agent = try await app.agent()
        let answer = try await agent.call("window_lease", ["window_id": Int(Desk.first.windowID)])
        #expect(answer["leased_window_id"] as? Int == Int(Desk.first.windowID))
        #expect(answer["advice"] != nil)
        await app.stop()
    }

    @Test func aWindowThatWasListedOnScreenIsLeasedAndWatchedOnAnotherSpace() async throws {
        let app = try TestApp()
        try await app.start()
        let agent = try await app.agent()
        _ = try await agent.call("windows_list")
        await app.catalog.learn().value
        showOtherSpace(app)
        let answer = try await agent.call("window_lease", ["window_id": Int(Desk.first.windowID)])
        #expect(answer["leased_window_id"] as? Int == Int(Desk.first.windowID))
        #expect(answer["advice"] == nil)
        try await eventually("the window is watched") { app.accessibility.isWatching(Desk.shownFirst) }
        #expect(await app.leases() == [Desk.first])
        await app.stop()
    }
}
