import Foundation
import SeatCore
import Testing
@testable import AXDriver
@testable import OverlayUI
@testable import PolypointerApp

/// The app as the person meets it: the menu says "Stopped", and no agent reads the windows of the person either.
@MainActor
@Suite struct StopReadTests {
    @Test(arguments: [StopCause.humanStop, .screenLocked, .macSlept, .otherUser])
    func nothingOfTheWindowsReachesAnAgentWhileEverybodyIsStopped(_ cause: StopCause) async throws {
        let window = FakeAccessibleApp()
        window.addButton(30, "Search")
        window.add(31, .init(role: "AXTextField", label: "Note", isField: true))
        let app = try TestApp(connect: { services, clock in
            let driver = window.driver(services, clock)
            return Drivers(backends: [driver], readers: [AccessibilityReader(driver: driver)])
        })
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }

        if cause == .humanStop {
            app.composition.stopAll()
        } else {
            app.sessionStop.set(cause)
            app.report(cause)
        }
        try await eventually("everybody is stopped") { await app.host.snapshot().isStopped }
        try await eventually("the menu says so") { app.overlay.menu.menu.items[0].title == "Stopped" }
        window.change(31) { $0.value = .text("written after the stop") }

        let answers = [
            try await agent.call("windows_list"),
            try await agent.call("observe", ["include_image": true]),
            try await agent.call("wait_for", ["condition": ["kind": "text_present", "text": "after the stop"]]),
            try await agent.call("window_lease", ["window_id": Int(Desk.second.windowID)]),
        ]
        for answer in answers {
            #expect(answer["error"] as? String == "stopped")
            #expect(Set(answer.keys) == ["error", "reason", "message"])
        }
        #expect(await app.host.snapshot().seats.compactMap(\.lease) == [Desk.first])

        if cause == .humanStop {
            try await app.resume()
            let seen = try await agent.call("observe")
            let values = (seen["elements"] as? [[String: Any]])?.compactMap { $0["value"] as? String } ?? []
            #expect(values.contains("written after the stop"))
        }
        await app.stop()
    }
}
