import Darwin
import Foundation
import SeatCore
import Synchronization
import Testing
@testable import CDPDriver

/// A socket whose other end is the test.
private final class ManualSocket: CDPSocket {
    private let state = Mutex<(sent: [JSONValue], isClosed: Bool)>(([], false))

    func send(_ message: Data) { state.withLock { $0.sent.append(JSONValue(parsing: message)!) } }
    func close() { state.withLock { $0.isClosed = true } }

    var sent: [JSONValue] { state.withLock { $0.sent } }
    var isClosed: Bool { state.withLock { $0.isClosed } }
}

struct ConnectionTests {
    private let clock = FakeClock()
    private let socket = ManualSocket()
    private let connection: CDPConnection

    init() {
        connection = CDPConnection(clock: clock)
        connection.start(on: socket)
    }

    private func answer(_ call: CDPCall, within timeout: Duration? = nil) async throws -> Result<JSONValue, CDPFailure> {
        try await CDPDriverTests.within { [connection, clock] in
            do throws(CDPFailure) {
                return .success(try await connection.answer(to: call, until: timeout.map { clock.now + $0 }))
            } catch {
                return .failure(error)
            }
        }
    }

    private func firstDrag(_ drags: AsyncStream<JSONValue>) async throws -> JSONValue? {
        try await CDPDriverTests.within { [connection, clock] in
            await connection.first(of: drags, in: "S1", until: clock.now + .seconds(1))
        }
    }

    private func receive(_ message: JSONValue) { connection.receive(.message(message.encoded!)) }

    @Test func anAnswerCountsOnlyForItsCommandAndSession() async throws {
        let first = connection.send("A", session: "S1"), second = connection.send("B", session: "S2")
        receive(["id": 1, "sessionId": "S2", "result": ["from": "another session"]])
        receive(["id": 99, "sessionId": "S1", "result": [:]])
        connection.receive(.message(Data("not json".utf8)))
        receive(["id": 2, "sessionId": "S2", "result": ["n": 2]])
        receive(["id": 1, "sessionId": "S1", "result": ["n": 1]])
        receive(["id": 1, "sessionId": "S1", "result": ["n": 3]])
        #expect(try await answer(first) == .success(["n": 1]))
        #expect(try await answer(second) == .success(["n": 2]))
    }

    @Test func aSilentBrowserHoldsNobodyLongerThanTheDeadline() async throws {
        let call = connection.send("Slow")
        let waiting = Task { try await answer(call, within: .seconds(3)) }
        try await within { [clock] in await clock.waitForSleeper(dueWithin: .seconds(3)) }
        clock.advance(by: .seconds(3))
        #expect(try await waiting.value == .failure(.noAnswer))
        // The late answer belongs to nobody, and the next command is not confused by it.
        let next = connection.send("Next")
        receive(["id": 1, "result": ["late": true]])
        receive(["id": 2, "result": ["n": 2]])
        #expect(try await answer(next) == .success(["n": 2]))
    }

    @Test func errorsSayWhetherAnythingCanHaveHappened() async throws {
        let cases: [(Int, String, CDPFailure)] = [
            (-32601, "'Input.setInterceptDrags' wasn't found", .unknownCommand), (-32602, "Invalid parameters", .invalidParameters),
            (-32001, "Session with given id not found.", .notSent), (-32000, "Cannot find context with specified id", .documentGone),
            (-32000, "Inspected target navigated or closed", .documentGone), (-32000, "Internal error", .failed),
        ]
        for (index, (code, text, expected)) in cases.enumerated() {
            let call = connection.send("X")
            receive(["id": .number(Double(index + 1)), "error": ["code": .number(Double(code)), "message": .string(text)]])
            #expect(try await answer(call) == .failure(expected), "\(text)")
        }
    }

    @Test(arguments: ["Inspector.targetCrashed", "Target.detachedFromTarget"])
    func aLostPageFailsItsOwnCommandsOnly(event: String) async throws {
        let lost = connection.send("A", session: "S1"), other = connection.send("B", session: "S2")
        let drags = connection.nextDrag(in: "S1")
        receive(event == "Target.detachedFromTarget"
            ? ["method": .string(event), "params": ["sessionId": "S1"]]
            : ["method": .string(event), "params": [:], "sessionId": "S1"])
        #expect(try await answer(lost) == .failure(.targetGone))
        #expect(try await firstDrag(drags) == nil)
        #expect(try await answer(connection.send("C", session: "S1")) == .failure(.notSent))
        receive(["id": 2, "sessionId": "S2", "result": [:]])
        #expect(try await answer(other) == .success([:]))
    }

    @Test func aDisconnectEndsEveryWait() async throws {
        let call = connection.send("A")
        connection.receive(.closed)
        #expect(try await answer(call) == .failure(.targetGone))
        #expect(try await answer(connection.send("B")) == .failure(.notSent))
        #expect(socket.sent.count == 1)
        #expect(!connection.isOpen)
    }

    @Test func anOversizedCommandIsNotSent() async throws {
        let text = String(repeating: "a", count: CDPConnection.maxOutgoingBytes)
        #expect(try await answer(connection.send("Input.insertText", ["text": .string(text)])) == .failure(.notSent))
        #expect(socket.sent.isEmpty)
    }

    @Test func aFloodOfEventsKeepsOnlyTheFirstDrag() async throws {
        let drags = connection.nextDrag(in: "S1")
        for number in 1...2000 {
            receive(["method": "Runtime.consoleAPICalled", "params": ["text": .string(String(repeating: "x", count: 500))], "sessionId": "S1"])
            receive(["method": "Input.dragIntercepted", "params": ["data": ["n": .number(Double(number))]], "sessionId": "S1"])
        }
        #expect(try await firstDrag(drags) == ["n": 1])
    }

    @Test func protocolValuesDoNotDescribeTheirContent() {
        let value: JSONValue = ["text": "my secret", "list": ["my secret"]]
        var dumped = ""
        dump(value, to: &dumped)
        #expect(!"\(value) \(String(reflecting: value)) \(dumped)".contains("secret"))
    }
}

struct EndpointTests {
    @Test(arguments: [
        "", "9222", "0\n/devtools/browser/0a1b2c3d-0000-4000-8000-0123456789ab", "99999\n/devtools/browser/0a1b2c3d-0000-4000-8000-0123456789ab",
        "9222\n/devtools/browser/", "9222\n@evil.test/devtools/browser/0a1b2c3d-0000-4000-8000-0123456789ab",
        "9222\n/devtools/browser/0a1b2c3d-0000-4000-8000-0123456789ab\nmore",
    ])
    func anythingButAPortAndASecretPathIsRefused(text: String) {
        #expect(BrowserEndpoint(activePortFile: Data(text.utf8)) == nil)
    }

    @Test func theAddressIsAlwaysThisMac() {
        #expect(Fixture.endpoint.url.absoluteString == "ws://127.0.0.1:9222/devtools/browser/0a1b2c3d-0000-4000-8000-0123456789ab")
    }

    /// Opens a listening socket in this process; nothing connects to it.
    private static func listen(on address: in_addr_t) throws -> (descriptor: Int32, port: UInt16) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var name = sockaddr_in()
        name.sin_family = sa_family_t(AF_INET)
        name.sin_addr.s_addr = address.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &name) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                try #require(bind(descriptor, pointer, length) == 0 && Darwin.listen(descriptor, 1) == 0)
                try #require(getsockname(descriptor, pointer, &length) == 0)
            }
        }
        return (descriptor, UInt16(bigEndian: name.sin_port))
    }

    private static func endpoint(_ port: UInt16) -> BrowserEndpoint {
        BrowserEndpoint(activePortFile: Data("\(port)\n\(Fixture.endpoint.path)".utf8))!
    }

    @Test func aPortBelongsToTheProcessThatListensOnIt() throws {
        let (descriptor, port) = try Self.listen(on: INADDR_LOOPBACK)
        #expect(Self.endpoint(port).isServed(by: getpid()))
        #expect(!Self.endpoint(port).isServed(by: getppid()))
        Darwin.close(descriptor)
        #expect(!Self.endpoint(port).isServed(by: getpid()))
    }

    @Test func aPortOtherMachinesCanReachIsRefused() throws {
        let (descriptor, port) = try Self.listen(on: INADDR_ANY)
        defer { Darwin.close(descriptor) }
        #expect(!Self.endpoint(port).isServed(by: getpid()))
    }

    @Test func aStolenPortIsNeverConnectedTo() async throws {
        let (descriptor, port) = try Self.listen(on: INADDR_LOOPBACK)
        defer { Darwin.close(descriptor) }
        let clock = FakeClock()
        let failure: CDPFailure? = try await within {
            do throws(CDPFailure) {
                _ = try await LoopbackSocketOpener(clock: clock).open(
                    Self.endpoint(port), pid: getppid(), until: clock.now + .seconds(1), receive: { _ in }
                )
                return nil
            } catch {
                return error
            }
        }
        #expect(failure == .notSent)
        var waiting = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        #expect(poll(&waiting, 1, 0) == 0)
    }
}
