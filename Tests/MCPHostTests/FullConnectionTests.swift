import Foundation
import MCP
import SeatCore
import SeatEngine
import Testing
@testable import MCPHost

/// A client whose requests fill every place still has its cancellations and the end of its input
/// heard at once. The clock never moves here, so no time limit can stand in for that.
@Suite struct FullConnectionTests {
    /// How the open requests are split over messages: below, at and above the limit of 64.
    static let splits = [[63], [64], [64, 1], [32, 31], [32, 32], [32, 33]]

    /// Messages with these numbers of requests. The first holds a click, and each batch holds a wait
    /// that never ends, so its one answer never comes. The rest are pings.
    static func messages(_ split: [Int]) -> [Value] {
        split.enumerated().map { index, size in
            let first = 900 + 100 * index
            let condition: Value = ["condition": ["kind": "text_present", "text": "never"]]
            let wait: Value = [
                "jsonrpc": "2.0", "id": .int(first + 1), "method": "tools/call", "params": ["name": "wait_for", "arguments": condition],
            ]
            let click: Value = [
                "jsonrpc": "2.0", "id": .int(first), "method": "tools/call",
                "params": ["name": "click", "arguments": .object(TestClient.clickArguments)],
            ]
            let calls = index == 0 ? [click, wait] : [wait]
            guard size > 1 else { return wait }
            return .array(calls + (0..<size - calls.count).map { ["jsonrpc": "2.0", "id": .int(first + 2 + $0), "method": "ping"] })
        }
    }

    @Test(arguments: splits) func theEndOfInputIsHeard(_ split: [Int]) async throws {
        let host = try await Host(observer: FakeObserver(gate: Signal()))
        let client = try host.client()
        try await client.initialize(version: "2025-03-26")
        _ = try await client.lease(FakeCatalog.first)
        for message in Self.messages(split) { try client.send(message) }
        try await host.events.wait { $0.contains { if case .finished = $0 { true } else { false } } }
        try await client.leave()
        #expect(client.receipts(for: 900) == ["done"])
        try await host.stop()
    }

    @Test(arguments: splits) func aCancelIsHeard(_ split: [Int]) async throws {
        let started = Signal()
        let host = try await Host(
            backend: FakeBackend(script: FakeBackend.pausing(started, Signal())), observer: FakeObserver(gate: Signal())
        )
        let client = try host.client()
        try await client.initialize(version: "2025-03-26")
        _ = try await client.lease(FakeCatalog.first)
        for message in Self.messages(split) { try client.send(message) }
        try await started.wait()
        try client.cancel(900)
        try await host.events.wait { events in
            events.contains { if case .finished(let receipt) = $0 { receipt.outcome == .stopped(.cancelled, eventsPosted: 1) } else { false } }
        }
        try await client.leave()
        #expect(client.receipts(for: 900) == ["stopped"])
        try await host.stop()
    }

    @Test(arguments: splits) func theRelayTellsTheReceiptAndSucceeds(_ split: [Int]) async throws {
        let relay = try await SignedRelay()
        let host = try await Host(observer: FakeObserver(gate: Signal()), peers: relay.verifier)
        let run = try RelayRun(relay.path, host.scratch.endpoint.path)
        try run.send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
            "protocolVersion": "2025-03-26", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"],
        ]])
        try run.send(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "window_lease", "arguments": ["window_id": 10]]])
        try await run.output.wait { $0.contains("leased_window_id") }
        for message in Self.messages(split) { try run.send(message) }
        try await host.events.wait { $0.contains { if case .finished = $0 { true } else { false } } }
        run.endInput()
        #expect(try await run.exitCode() == 0)
        #expect(run.output.value.contains(#""outcome":"done""#))
        #expect(run.output.value.contains("seat_closed"))
        #expect(run.errors.value.isEmpty)
        try await host.stop()
    }

    /// The SDK takes a message with a result for an answer to a request of its own, whatever else is
    /// in it, and says nothing.
    @Test(arguments: [#""result":{}"#, #""error":{"code":1,"message":"x"}"#])
    func messagesThatReadAsAnswersDoNotFillAnything(_ field: String) async throws {
        let host = try await Host()
        let client = try await host.seated()
        for id in 0..<2 * SeatServerLimits().unansweredRequests {
            client.send(raw: #"{"jsonrpc":"2.0","id":\#(5000 + id),"method":"ping",\#(field)}"# + "\n")
        }
        #expect(try await client.call("windows_list")["windows"] != nil)
        try await host.stop()
    }
}
