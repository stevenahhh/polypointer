import SeatCore
import Testing
@testable import MCPHost

/// The person takes back an answer about an app.
@Suite struct DecisionTests {
    @Test func aDeniedAppLosesItsConnectionsAndNoOtherAppDoes() async throws {
        let app = FakePeers.app, other = FakePeers.otherApp, prompt = FakePrompt()
        // Each connection is looked at twice.
        let host = try await Host(
            peers: FakePeers(.success(app), .success(app), .success(other), .success(other), .success(app)), prompt: prompt
        )
        let client = try await host.seated(FakeCatalog.first), neighbor = try await host.seated()
        await host.server.deny(app.identity)
        try await client.ended()
        try await host.closedSeats(1)
        #expect(try await neighbor.lease(FakeCatalog.first)["leased_window_id"] == .int(Int(FakeCatalog.first.windowID)))

        #expect(try await host.client().refusal() == "The person did not allow this program to connect.")
        #expect(prompt.requests.value.count == 2)
        await host.server.forget(app.identity)
        _ = try await host.seated()
        #expect(prompt.requests.value.count == 3)
        try await host.stop()
    }

    /// Which app is behind a connection is noted before the question. Noted after the answer, a connection that gets
    /// it just then would stay.
    @Test func aDeniedAppLosesAConnectionThatStillWaitsForItsAnswer() async throws {
        let gate = Signal(), prompt = FakePrompt(gate: gate), host = try await Host(prompt: prompt), client = try host.client()
        _ = try await prompt.requests.wait { $0.count == 1 }
        await host.server.deny(FakePeers.app.identity)
        try await client.ended()
        gate.fire()
        try await host.stop()
        #expect(!host.events.value.contains { if case .opened = $0 { true } else { false } })
    }

    @Test func everyDecisionIsReported() async throws {
        let prompt = FakePrompt(), approvals = LaunchApprovals(prompt: prompt, clock: ManualClock(), timeout: .seconds(60))
        var reports = approvals.changes.makeAsyncIterator()
        func next() async -> [LaunchDecision]? { await reports.next() }
        _ = await approvals.answer(for: FakePeers.app)
        #expect(await next() == [LaunchDecision(app: FakePeers.app, isAllowed: true)])
        await approvals.deny(FakePeers.app.identity)
        #expect(await next() == [LaunchDecision(app: FakePeers.app, isAllowed: false)])
        #expect(await approvals.answer(for: FakePeers.app) == .denied)
        await approvals.forget(FakePeers.app.identity)
        #expect(await next() == [])
        await approvals.close()
        #expect(await next() == nil)
    }
}
