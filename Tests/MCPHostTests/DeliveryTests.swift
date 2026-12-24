import Darwin
import Foundation
import MCP
import SeatCore
import SeatEngine
import Synchronization
import Testing
@testable import MCPHost

/// Every action the engine finished must reach a client that can still read. Each test repeats the
/// race it is about with different timing, because the SDK can drop a response at several points after
/// a tool returned. No test depends on a pause being long enough.
@Suite struct DeliveryTests {
    static let delays: [UInt32] = [0, 20, 50, 100, 200, 400]

    @Test(arguments: delays) func theEndOfInputRightAfterAClickLosesNoReceipt(_ microseconds: UInt32) async throws {
        let backend = FakeBackend()
        let host = try await Host(backend: backend)
        for round in 0..<60 {
            let client = try await host.seated(FakeCatalog.first)
            let id = try client.startCall("click", ["target": ["element": .string("e\(round)")]])
            usleep(microseconds)
            try await client.leave()
            // An action of an earlier round can arrive at the backend late, so this one has a target of its own.
            let own = Intent.click(.element(ElementRef(token: "e\(round)")))
            let performed = backend.seen.value.contains { $0.intent == own }
            #expect(!performed || client.receipts(for: id).count == 1)
        }
        try await host.stop()
    }

    @Test(arguments: delays) func cancellingRightAfterAClickLosesNoReceipt(_ microseconds: UInt32) async throws {
        let backend = FakeBackend()
        let host = try await Host(backend: backend)
        for round in 0..<60 {
            let client = try await host.seated(FakeCatalog.first)
            let id = try client.startCall("click", ["target": ["element": .string("e\(round)")]])
            usleep(microseconds)
            try client.cancel(id)
            _ = try await client.call("windows_list")
            try await client.leave()
            // An action of an earlier round can arrive at the backend late, so this one has a target of its own.
            let own = Intent.click(.element(ElementRef(token: "e\(round)")))
            let performed = backend.seen.value.contains { $0.intent == own }
            #expect(!performed || client.receipts(for: id).count == 1)
        }
        try await host.stop()
    }

    @Test func stoppingTheHostDuringAnActionLosesNoReceipt() async throws {
        for _ in 0..<60 {
            let started = Signal(), never = Signal()
            let host = try await Host(backend: FakeBackend(script: FakeBackend.pausing(started, never)))
            let client = try await host.seated(FakeCatalog.first)
            let id = try client.startCall("click", .object(TestClient.clickArguments))
            try await started.wait()
            try await host.stop()
            try await client.ended()
            #expect(client.receipts(for: id) == ["stopped"])
        }
    }

    /// The answer to the click waits behind a large one when the client ends its input. The closing
    /// report must wait for it too, or the client would be told twice.
    @Test func aReceiptStillBeingWrittenIsNotReportedAgain() async throws {
        let observer = FakeObserver(image: ObservedImage(data: Data(count: 1 << 20), mimeType: "image/png", scale: 2))
        let host = try await Host(observer: observer)
        let client = try host.client(reading: false)
        // Leased from here, so that the large answer is the first thing that is sent.
        let events = try await host.events.wait { !$0.isEmpty }
        let seat = try #require(events.lazy.compactMap { if case .opened(let seat) = $0 { seat } else { nil } }.first)
        try await host.app.engine.lease(LeaseCandidate(window: FakeCatalog.first, bundleIdentifier: "com.example.editor"), for: seat)
        _ = try client.startCall("observe", ["include_image": true])
        try await host.awake.sleepBegan(SeatServerLimits().sendTimeout)
        _ = try client.startCall("click", .object(TestClient.clickArguments))
        try await host.awake.sleepBegan(SeatServerLimits().sendTimeout, times: 2)
        client.endInput()
        try await host.closedSeats(1)
        client.startReading()
        try await client.ended()
        #expect(client.copies(ofReceipt: 1) == 1)
        try await host.stop()
    }

    @Test func aBatchCutOffByTheEndOfInputLosesNoReceipt() async throws {
        for _ in 0..<20 {
            let observer = FakeObserver(gate: Signal())
            let host = try await Host(observer: observer)
            let client = try host.client()
            try await client.initialize(version: "2025-03-26")
            _ = try await client.lease(FakeCatalog.first)
            try client.send([
                ["jsonrpc": "2.0", "id": 900, "method": "tools/call", "params": ["name": "click", "arguments": .object(TestClient.clickArguments)]],
                ["jsonrpc": "2.0", "id": 901, "method": "tools/call", "params": ["name": "observe", "arguments": [:]]],
            ])
            try await observer.started.wait()
            try await host.events.wait { $0.contains { if case .finished = $0 { true } else { false } } }
            try await client.leave()
            #expect(client.receipts(for: 900) == ["done"])
            try await host.stop()
        }
    }
}

private let brokenPipeSignals = Atomic<Int>(0)

@Suite struct ClosedClientTests {
    init() { _ = signal(SIGPIPE) { _ in brokenPipeSignals.add(1, ordering: .relaxed) } }

    @Test func clientsThatCloseAtOnceRaiseNoSignal() async throws {
        let host = try await Host()
        // Some find the queue of the socket full, which is fine: the others do the work.
        for _ in 0..<500 { _ = try? TestClient(path: host.scratch.endpoint.path, reading: false) }
        try await host.stop()
        #expect(brokenPipeSignals.load(ordering: .relaxed) == 0)
    }

    @Test func aConnectionWhoseClientHasAlreadyLeftRaisesNoSignal() async throws {
        let host = try await Host()
        for _ in 0..<20 {
            var ends: [Int32] = [0, 0]
            try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
            close(ends[1])
            await host.server.accept(ends[0])
        }
        try await host.stop()
        #expect(brokenPipeSignals.load(ordering: .relaxed) == 0)
    }

    @Test func aRefusalOfAClientThatLeftRaisesNoSignal() async throws {
        let gate = Signal()
        let prompt = FakePrompt(.denied, gate: gate)
        let host = try await Host(prompt: prompt)
        let clients = try (0..<10).map { _ in try host.client() }
        try await prompt.requests.wait { !$0.isEmpty }
        for client in clients { client.disconnect() }
        gate.fire()
        try await host.stop()
        #expect(brokenPipeSignals.load(ordering: .relaxed) == 0)
    }

    @Test func clientsThatLeaveDuringTheirAnswersRaiseNoSignal() async throws {
        let image = ObservedImage(data: Data(count: 1 << 20), mimeType: "image/png", scale: 2)
        let host = try await Host(observer: FakeObserver(image: image))
        for round in 0..<40 {
            let client = try await host.seated()
            // The seat before gives up the window only after it was reported closed.
            try await within { while try await client.lease(FakeCatalog.first)["error"] != nil {} }
            _ = try client.startCall("observe", ["include_image": true])
            _ = try client.startCall("click", .object(TestClient.clickArguments))
            usleep(UInt32(round * 25))
            client.disconnect()
            try await client.ended()
            try await host.closedSeats(round + 1)
        }
        try await host.stop()
        #expect(brokenPipeSignals.load(ordering: .relaxed) == 0)
    }
}
