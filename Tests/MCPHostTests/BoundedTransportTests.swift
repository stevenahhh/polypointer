import Darwin
import Foundation
import Logging
import MCP
import SeatCore
import SeatEngine
import Testing
@testable import MCPHost

/// Stands in for the half of the SDK's transport that writes: every send waits for `gate`, then
/// fails if it is told to.
private actor FakeWriter: Transport {
    nonisolated let logger = Logger(label: "test", factory: { _ in SwiftLogNoOpLogHandler() })
    nonisolated let entered = Watched(0)
    private let gate: Signal?
    private let fails: Bool

    init(gate: Signal? = nil, fails: Bool = false) {
        self.gate = gate
        self.fails = fails
    }

    func connect() async throws {}
    func disconnect() async {}
    func receive() async -> AsyncThrowingStream<Data, any Error> { AsyncThrowingStream { nil } }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        entered.update { $0 += 1 }
        await gate?.hold()
        if fails { throw MCPError.connectionClosed }
    }
}

/// A transport over one end of a socket pair, and what it read and reported as written.
private final class Line: Sendable {
    let transport: BoundedTransport
    let messages: AsyncThrowingStream<Data, any Error>
    let leased = Watched<WindowRef?>(nil)
    let read = Watched<[String]>([])
    let ended = Signal()
    let failed = Signal()
    let written = Watched<[Data]>([])
    private let own: Int32
    private let peer: Watched<Int32?>

    init(
        limit: Int, writer: FakeWriter = FakeWriter(), messageBytes: Int = SeatServerLimits().messageBytes,
        heldBytes: Int = SeatServerLimits().heldBytes, iterating: Bool = true
    ) async throws {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        try #require(fcntl(ends[0], F_SETFL, O_NONBLOCK) == 0)
        own = ends[0]
        peer = Watched(ends[1])
        var limits = SeatServerLimits()
        limits.unansweredRequests = limit
        limits.messageBytes = messageBytes
        limits.heldBytes = heldBytes
        transport = BoundedTransport(writer, reading: own, clock: ManualClock(), limits: limits, leasedWindow: { [leased] in leased.value }, written: { [written] data in
            written.update { $0.append(data) }
        })
        messages = await transport.receive()
        guard iterating else { return }
        Task { [messages, read, ended, failed] in
            defer { ended.fire() }
            do {
                for try await message in messages { read.update { $0.append(String(decoding: message, as: UTF8.self)) } }
            } catch {
                failed.fire()
            }
        }
    }

    func send(_ lines: String...) {
        let bytes = Array(lines.map { $0 + "\n" }.joined().utf8)
        _ = write(peer.value!, bytes, bytes.count)
    }

    func hangUp() {
        if let descriptor = peer.update({ peer in defer { peer = nil }; return peer }) { close(descriptor) }
    }

    func answer(_ ids: Int...) async throws {
        let answers = ids.map { #"{"id":\#($0),"jsonrpc":"2.0","result":{}}"# }
        let message = ids.count == 1 ? answers[0] : "[" + answers.joined(separator: ",") + "]"
        try await transport.send(Data(message.utf8), options: TransportSendOptions())
    }

    /// Waits until the server got `count` messages and others are held back.
    func holds(after count: Int, at location: SourceLocation = #_sourceLocation) async throws {
        try await within(at: location) { while !(await self.transport.isHolding && self.read.value.count == count) { await Task.yield() } }
    }

    func endInput() { shutdown(peer.value!, SHUT_WR) }

    /// Ends the reading before the descriptor goes away.
    func finish() async throws {
        try await within { await self.transport.disconnect() }
        close(own)
        hangUp()
    }

    static func request(_ id: Int) -> String { #"{"id":\#(id),"jsonrpc":"2.0","method":"ping"}"# }
    static func batch(_ messages: String...) -> String { "[" + messages.joined(separator: ",") + "]" }

    /// The ids in the batch that the server got as its message at `index`.
    func ids(at index: Int) throws -> [Int] {
        try JSONDecoder().decode([Value].self, from: Data(read.value[index].utf8)).compactMap { $0.objectValue?["id"]?.intValue }
    }

    static func cancel(_ id: Int) -> String {
        #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":\#(id)}}"#
    }
}

@Suite struct BoundedTransportTests {
    @Test func messagesWaitAtTheLimitAndStartInOrderWithEachAnswer() async throws {
        let line = try await Line(limit: 3)
        line.send(Line.request(1), Line.request(2), Line.request(3), Line.request(4), Line.request(5), Line.request(6))
        try await line.holds(after: 3)
        try await line.answer(2)
        try await line.holds(after: 4)
        try await line.answer(1)
        try await line.holds(after: 5)
        #expect(line.read.value == (1...5).map(Line.request))
        try await line.finish()
    }

    @Test func anAnswerCountsUntilItWasWritten() async throws {
        let gate = Signal(), writer = FakeWriter(gate: gate)
        let line = try await Line(limit: 2, writer: writer)
        line.send(Line.request(1))
        try await line.read.wait { $0.count == 1 }
        let answer = Task { try await line.answer(1) }
        try await writer.entered.wait { $0 == 1 }
        line.send(Line.request(2), Line.request(3), Line.request(4))
        try await line.holds(after: 2)
        gate.fire()
        try await within { try await answer.value }
        try await line.holds(after: 3)
        try await line.finish()
    }

    /// The SDK never answers a cancelled request, so its place is free.
    @Test func aCancellationOvertakesWhatWaitsAndFreesItsPlace() async throws {
        let line = try await Line(limit: 2)
        line.send(Line.request(1), Line.request(2), Line.request(3), Line.request(4))
        try await line.holds(after: 2)
        line.send(Line.cancel(1))
        try await line.holds(after: 4)
        #expect(line.read.value.count == 4)
        let third = try JSONDecoder().decode(Value.self, from: Data(line.read.value[2].utf8))
        #expect(third == ["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 1]])
        #expect(line.read.value[3] == Line.request(3))
        try await line.finish()
    }

    @Test func aRequestCancelledBeforeItStartedNeverStarts() async throws {
        let line = try await Line(limit: 3)
        line.send(Line.batch(Line.request(1), Line.request(2), Line.request(3)))
        line.send(Line.request(4), Line.batch(Line.request(5), Line.request(6)), Line.request(7), Line.request(8))
        try await line.holds(after: 1)
        // In a batch, too, a cancellation counts at once.
        line.send(Line.cancel(4), Line.batch(Line.cancel(5), Line.request(9), Line.cancel(9)), Line.cancel(7), Line.request(10))
        // Its effect shows that everything before it was read. It frees one place.
        line.send(Line.cancel(1))
        try await line.holds(after: 3)
        #expect(try line.ids(at: 2) == [6])
        try await line.answer(2, 3)
        try await line.read.wait { $0.count == 5 }
        #expect(line.read.value.suffix(2) == [Line.request(8), Line.request(10)])
        try await line.finish()
    }

    @Test func aRequestIsForTheWindowThatWasLeasedWhenItStarted() async throws {
        let line = try await Line(limit: 2)
        line.leased.update { $0 = FakeCatalog.first }
        line.send(Line.request(1), Line.request(2), Line.request(3))
        try await line.holds(after: 2)
        line.leased.update { $0 = FakeCatalog.second }
        #expect(await line.transport.window(of: 1) == FakeCatalog.first)
        try await line.answer(1)
        try await line.read.wait { $0.count == 3 }
        #expect(await line.transport.window(of: 1) == nil)
        #expect(await line.transport.window(of: 2) == FakeCatalog.first)
        #expect(await line.transport.window(of: 3) == FakeCatalog.second)
        try await line.finish()
    }

    @Test func theRequestsOfABatchCountOneByOneUntilItsOneAnswer() async throws {
        let line = try await Line(limit: 4)
        line.send(Line.batch(Line.request(1), Line.request(2), Line.request(3)), Line.request(4), Line.request(5), Line.request(6))
        try await line.holds(after: 2)
        try await line.answer(1, 2, 3)
        try await line.read.wait { $0.count == 4 }
        try await line.finish()
    }

    @Test func aBatchAtTheLimitStartsAndALargerOneIsRefused() async throws {
        let line = try await Line(limit: 2)
        let allowed = Line.batch(Line.request(1), Line.request(2))
        line.send(allowed, Line.batch(Line.request(3), Line.cancel(1), Line.request(4)), Line.request(5))
        try await line.holds(after: 1)
        try await line.answer(1, 2)
        try await line.read.wait { $0.count == 2 }
        #expect(line.read.value == [allowed, Line.request(5)])
        let written = try await line.written.wait { $0.count == 2 }
        let answer = try JSONDecoder().decode([Value].self, from: written[1])
        #expect(answer.map { $0.objectValue?["id"] } == [3, 4])
        #expect(answer.allSatisfy { $0.objectValue?["error"]?.objectValue?["code"] == -32600 })
        try await line.finish()
    }

    /// The SDK would drop some of its own error answers to such ids, and their places stay taken.
    @Test func aRequestWithAVeryLongIDIsRefused() async throws {
        let line = try await Line(limit: 1)
        let longest = String(repeating: "i", count: BoundedTransport.longestID)
        line.send(#"{"id":"\#(longest)i","jsonrpc":"2.0","method":"ping"}"#, #"{"id":"\#(longest)","jsonrpc":"2.0","method":"ping"}"#)
        try await line.read.wait { $0.count == 1 }
        #expect(line.read.value[0].contains(#""\#(longest)""#))
        let answer = try JSONDecoder().decode(Value.self, from: #require(line.written.value.first)).objectValue
        #expect(answer?["id"] == .string(longest + "i"))
        #expect(answer?["error"]?.objectValue?["code"] == -32600)
        try await line.finish()
    }

    @Test func messagesThatNeedNoAnswerDoNotCount() async throws {
        let line = try await Line(limit: 1)
        let notification = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        line.send(notification, notification, #"{"id":9,"jsonrpc":"2.0","result":{}}"#, Line.request(1), Line.request(2))
        try await line.holds(after: 4)
        try await line.finish()
    }

    /// Whether the client only ended its input or is gone; nothing that waited starts any more.
    @Test(arguments: [false, true]) func theEndOfTheInputIsHeardWhileMessagesWait(_ leaves: Bool) async throws {
        let line = try await Line(limit: 1)
        line.send(Line.request(1), Line.request(2))
        try await line.holds(after: 1)
        if leaves { line.hangUp() } else { line.endInput() }
        try await line.ended.wait()
        #expect(line.read.value == [Line.request(1)])
        try await line.finish()
    }

    /// With too many bytes waiting nobody reads, and the end of the input must still be heard.
    @Test(arguments: [false, true]) func theEndOfTheInputIsHeardWhileNobodyReads(_ leaves: Bool) async throws {
        let line = try await Line(limit: 1, heldBytes: 1000)
        line.send(Line.request(1))
        try await line.read.wait { $0.count == 1 }
        for id in 2...10 { line.send(Line.request(id)) }
        try await within { while await line.transport.isReading { await Task.yield() } }
        if leaves { line.hangUp() } else { line.endInput() }
        try await line.ended.wait()
        #expect(line.read.value == [Line.request(1)])
        try await line.finish()
    }

    @Test func readingGoesOnOnceFewerBytesWait() async throws {
        let line = try await Line(limit: 1, heldBytes: 1000)
        for id in 1...10 { line.send(Line.request(id)) }
        try await within { while await line.transport.isReading { await Task.yield() } }
        for id in 1...10 {
            try await line.read.wait { $0.count == id }
            try await line.answer(id)
        }
        #expect(line.read.value == (1...10).map(Line.request))
        try await line.finish()
    }

    @Test func disconnectingEndsTheReadingWhileMessagesWait() async throws {
        let line = try await Line(limit: 1, heldBytes: 1000)
        for id in 1...10 { line.send(Line.request(id)) }
        try await within { while await line.transport.isReading { await Task.yield() } }
        try await within { await line.transport.disconnect() }
        try await line.ended.wait()
        try await line.finish()
    }

    /// The server was busy when the connection was cut, and asks for the next message afterwards.
    @Test func nothingThatWaitedStartsAfterTheConnectionWasCut() async throws {
        let line = try await Line(limit: 1, heldBytes: 1, iterating: false)
        line.send(Line.request(1))
        try await within { while await line.transport.isReading { await Task.yield() } }
        try await within { await line.transport.disconnect() }
        try await within { for try await message in line.messages { Issue.record("started \(message.count) bytes") } }
        try await line.finish()
    }

    /// Cuts the connection at another point of the reading each time.
    @Test func nothingReadWhileTheConnectionIsCutStarts() async throws {
        for round in 0..<100 {
            let line = try await Line(limit: 1, iterating: false)
            for id in 1...150 { line.send(Line.request(id)) }
            for _ in 0..<round { await Task.yield() }
            try await within { await line.transport.disconnect() }
            let started = Watched(0)
            try await within { for try await _ in line.messages { started.update { $0 += 1 } } }
            #expect(started.value == 0)
            try await line.finish()
        }
    }

    /// The whole line arrives in one read, so it is judged as a complete line.
    @Test func aCompleteLineAboveTheLimitEndsTheReadingAndOneAtTheLimitDoesNot() async throws {
        let request = Line.request(1)
        for extra in [0, 1] {
            let line = try await Line(limit: 2, messageBytes: 100)
            line.send(request + String(repeating: " ", count: 100 + extra - request.utf8.count), Line.request(2))
            if extra == 0 {
                try await line.read.wait { $0.count == 2 }
                #expect(!line.failed.value)
            } else {
                try await line.ended.wait()
                #expect(line.failed.value)
                #expect(line.read.value.isEmpty)
            }
            try await line.finish()
        }
    }

    @Test func aMessageIsReportedOnlyAfterItWasWritten() async throws {
        let gate = Signal(), writer = FakeWriter(gate: gate)
        let line = try await Line(limit: 1, writer: writer)
        let answer = Task { try await line.answer(1) }
        try await writer.entered.wait { $0 == 1 }
        #expect(line.written.value.isEmpty)
        gate.fire()
        try await within { try await answer.value }
        #expect(line.written.value.count == 1)
        try await line.finish()

        let broken = try await Line(limit: 1, writer: FakeWriter(fails: true))
        await #expect(throws: MCPError.self) { try await broken.answer(1) }
        #expect(broken.written.value.isEmpty)
        try await broken.finish()
    }
}

/// The same limit through the whole server.
@Suite struct FloodTests {
    private static func flood(_ client: TestClient, _ count: Int) -> Watched<[Int]?> {
        let sent = Watched<[Int]?>(nil)
        Thread.detachNewThread {
            let ids = (0..<count).compactMap { _ in try? client.startCall("windows_list") }
            sent.update { $0 = ids }
        }
        return sent
    }

    @Test func everyRequestOfAFloodIsAnsweredOnceAndOthersAreServedMeanwhile() async throws {
        let host = try await Host()
        let client = try host.client(reading: false)
        let sent = Self.flood(client, 1000)
        // An answer is stuck, because nobody reads it.
        try await host.clock.sleepBegan(SeatServerLimits().sendTimeout)
        let other = try await host.seated(FakeCatalog.first)
        #expect(try await other.click()["outcome"] == "done")
        client.startReading()
        let ids = try #require(try await sent.wait { $0 != nil })
        // Ending the input any earlier would cancel the last requests.
        try await client.waitForAnswers(ids.count)
        try await client.leave()
        #expect(client.answered.sorted() == ids.sorted())
        try await host.stop()
    }

    @Test func aFloodingClientThatLeavesFreesItsSeatAtOnce() async throws {
        let host = try await Host()
        let client = try host.client(reading: false)
        let sent = Self.flood(client, 1000)
        try await host.clock.sleepBegan(SeatServerLimits().sendTimeout)
        // Ends the blocked writes, so that no thread uses the descriptor when it is closed.
        client.disconnect()
        try await sent.wait { $0 != nil }
        client.close()
        // The clock never moves, so no time limit can have ended this.
        try await host.closedSeats(1)
        try await host.stop()
    }

    @Test func theServerStopsDuringAFlood() async throws {
        let host = try await Host()
        let client = try host.client(reading: false)
        _ = Self.flood(client, 1000)
        try await host.clock.sleepBegan(SeatServerLimits().sendTimeout)
        let timeouts = host.clock.keepExpiring(SeatServerLimits().closeTimeout)
        defer { timeouts.cancel() }
        try await host.stop()
    }

    /// These streams are never answered while they are open, so without a limit of their own they
    /// would stop the reading for good.
    @Test func openStreamsDoNotStopTheReading() async throws {
        let host = try await Host()
        let client = try host.client()
        let meta: Value = [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientInfo": ["name": "test", "version": "1"],
            "io.modelcontextprotocol/clientCapabilities": [:],
        ]
        // In a thread of its own, because these writes block when nobody reads them.
        let last = Watched<Int?>(nil)
        Thread.detachNewThread {
            for _ in 0..<2000 { _ = try? client.request("subscriptions/listen", ["_meta": meta, "notifications": [:]]) }
            let id = try? client.request("tools/list", ["_meta": meta])
            last.update { $0 = id }
        }
        let id = try #require(try await last.wait { $0 != nil })
        #expect(try await client.response(id)["result"] != nil)
        try await host.stop()
    }
}
