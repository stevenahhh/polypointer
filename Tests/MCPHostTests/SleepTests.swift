import Foundation
import SeatCore
import SeatEngine
import Testing
@testable import MCPHost

/// The Mac sleeps while an answer waits, because the client is not reading. On `host.clock` time goes on
/// during the sleep, on `host.awake` it does not.
@Suite struct SleepTests {
    private static let sleep = Duration.seconds(20 * 60)

    private static func host(_ peers: any PeerVerifying = FakePeers(.success(FakePeers.app))) async throws -> Host {
        try await Host(
            observer: FakeObserver(image: ObservedImage(data: Data(count: 1 << 20), mimeType: "image/png", scale: 2)), peers: peers
        )
    }

    /// Leased from here, so that the large answer is the first thing that is sent.
    private static func lease(_ host: Host) async throws {
        let events = try await host.events.wait { !$0.isEmpty }
        let seat = try #require(events.lazy.compactMap { if case .opened(let seat) = $0 { seat } else { nil } }.first)
        try await host.app.engine.lease(LeaseCandidate(window: FakeCatalog.first, bundleIdentifier: "com.example.editor"), for: seat)
    }

    private static func waitUntilAnswersWait(_ host: Host, _ count: Int) async throws {
        try await host.awake.sleepBegan(SeatServerLimits().sendTimeout, times: count)
    }

    @Test(arguments: [false, true]) func aSleepWhileAReceiptWaitsLosesNothing(_ closing: Bool) async throws {
        let host = try await Self.host()
        let client = try host.client(reading: false)
        try await Self.lease(host)
        _ = try client.startCall("observe", ["include_image": true])
        try await Self.waitUntilAnswersWait(host, 1)
        let id = try client.startCall("click", .object(TestClient.clickArguments))
        try await Self.waitUntilAnswersWait(host, 2)
        if closing {
            client.endInput()
            try await host.awake.sleepBegan(SeatServerLimits().closeTimeout)
        }
        host.clock.pass(Self.sleep)
        client.startReading()
        if !closing {
            _ = try await client.response(id)
            client.endInput()
        }
        try await client.ended()
        #expect(client.receipts(for: id) == ["done"])
        try await host.stop()
    }

    @Test(arguments: [false, true]) func theRelayFailsUnlessEverythingWasTold(_ isCutOff: Bool) async throws {
        let relay = try await SignedRelay()
        let host = try await Self.host(relay.verifier)
        let run = try RelayRun(relay.path, host.scratch.endpoint.path, reading: false)
        try await Self.lease(host)
        try run.send(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "observe", "arguments": ["include_image": true]]])
        try await Self.waitUntilAnswersWait(host, 1)
        try run.send(["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "click", "arguments": .object(TestClient.clickArguments)]])
        try await Self.waitUntilAnswersWait(host, 2)
        run.endInput()
        try await host.awake.sleepBegan(SeatServerLimits().closeTimeout)
        host.clock.pass(Self.sleep)
        if isCutOff {
            try await host.awake.expire(SeatServerLimits().closeTimeout)
            try await host.stop()
        }
        run.startReading()
        #expect(try await run.exitCode() == (isCutOff ? 1 : 0))
        #expect(run.output.value.contains(#""outcome":"done""#) == !isCutOff)
        #expect(run.errors.value.contains("without a receipt") == isCutOff)
        #expect(!run.output.value.utf8.contains(RelaySocket.everythingTold))
        try await host.stop()
    }
}
