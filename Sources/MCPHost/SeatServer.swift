import Darwin
import Foundation
import Logging
import MCP
import SeatCore
import SeatEngine
import System
import os

public struct SeatServerLimits: Sendable {
    /// How long the human has to answer the question about a launching app.
    public var promptTimeout: Duration = .seconds(60)
    /// How long reading windows may take.
    public var readTimeout: Duration = .seconds(10)
    /// How long one message may take to reach a client before the client counts as stuck.
    public var sendTimeout: Duration = .seconds(30)
    /// How long a closing connection may take to tell its client what is still untold. Together with
    /// the engine's release timeout it must stay below the time the relay waits for the end.
    public var closeTimeout: Duration = .seconds(5)
    public var messageBytes = 1 << 20
    /// Unsent bytes one client may let pile up.
    public var backlogBytes = 64 << 20
    public var concurrentCalls = 8
    /// Connections in any state, including those that wait for the human.
    public var connections = 16

    public init() {}
}

/// Serves MCP on a Unix socket. One connection is one seat and one lease owner. It holds the
/// engine but not the `SeatHost`, so nothing a client sends can resume after a stop.
///
/// A client learns the receipt of every action as long as it can still read: in the response, in a
/// later result, or in a last `notifications/message` with the event `seat_closed`, which is sent
/// when the client ended its input or the server stops. If the client is gone or takes longer than
/// `closeTimeout` to read, nobody can be told and the receipts are lost.
public actor SeatServer {
    private enum Phase {
        case idle
        case listening(ListeningSocket)
        case stopped
    }

    private let engine: SeatEngine
    private let windows: any WindowListing
    private let observer: any WindowObserving
    private let peers: any PeerVerifying
    private let approvals: LaunchApprovals
    private let clock: any EngineClock
    private let limits: SeatServerLimits
    private let log = os.Logger(subsystem: "local.polypointer.app", category: "mcp")

    private var phase = Phase.idle
    private var connections: [UInt64: Task<Void, Never>] = [:]
    private var nextConnection: UInt64 = 0

    public init(
        engine: SeatEngine, windows: any WindowListing, observer: any WindowObserving, peers: any PeerVerifying,
        prompt: any LaunchPrompt, clock: any EngineClock = SystemEngineClock(), limits: SeatServerLimits = SeatServerLimits()
    ) {
        self.engine = engine
        self.windows = windows
        self.observer = observer
        self.peers = peers
        self.clock = clock
        self.limits = limits
        approvals = LaunchApprovals(prompt: prompt, clock: clock, timeout: limits.promptTimeout)
    }

    /// Starts listening. A server listens once: after `stop`, make a new one.
    public func start(at endpoint: SocketEndpoint = .standard) throws(EndpointError) {
        guard case .idle = phase else { throw .hostAlreadyRunning }
        phase = .listening(try ListeningSocket(endpoint) { [weak self] descriptor in
            Task {
                guard let self else {
                    close(descriptor)
                    return
                }
                await self.accept(descriptor)
            }
        })
    }

    /// Stops listening, closes every seat and returns once all connections have ended.
    public func stop() async {
        if case .listening(let socket) = phase { socket.close() }
        phase = .stopped
        await approvals.close()
        let open = Array(connections.values)
        for connection in open { connection.cancel() }
        for connection in open { await connection.value }
    }

    /// Takes over a new connection. Nothing is written to it unless SO_NOSIGPIPE is set, because
    /// a write to a client that left would otherwise end this process. Setting it fails when the
    /// client has already left, and then nobody is there to read anything.
    func accept(_ descriptor: Int32) {
        var on: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
            fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0
        else {
            close(descriptor)
            return
        }
        guard case .listening = phase, connections.count < limits.connections else {
            refuse(descriptor, .tooManyConnections)
            close(descriptor)
            return
        }
        nextConnection += 1
        let id = nextConnection
        connections[id] = Task {
            if let refusal = await self.serve(descriptor) { self.refuse(descriptor, refusal) }
            close(descriptor)
            self.connections[id] = nil
        }
    }

    /// Runs one connection to its end, or returns why it was refused before it got a seat.
    private nonisolated func serve(_ descriptor: Int32) async -> ConnectionRefusal? {
        guard let peer = PeerToken(socket: descriptor) else { return .peer(.notTheRelay) }
        let app: LaunchingApp
        switch await launchingApp(of: peer) {
        case .success(let found): app = found
        case .failure(let refusal): return refusal
        }
        switch await approvals.answer(for: app) {
        case .approved: break
        case .denied: return .deniedByPerson
        case nil: return .noAnswer
        }
        // The question can stay open for a minute; the peer and its parent must still be the same.
        guard PeerToken(socket: descriptor) == peer, case .success(app) = await launchingApp(of: peer) else {
            return .peer(.launcherExited)
        }
        guard !Task.isCancelled else { return .hostStopping }

        let seat: SeatID
        do throws(SeatError) { seat = try await engine.openSeat() } catch { return .noFreeSeat }
        let session = SeatSession(
            seat: seat, engine: engine, windows: windows, observer: observer, clock: clock, limits: limits
        )
        let server = await Self.server(for: session)
        let socket = FileDescriptor(rawValue: descriptor)
        let transport = BoundedTransport(
            StdioTransport(input: socket, output: socket, maximumMessageLength: limits.messageBytes),
            clock: clock, timeout: limits.sendTimeout, backlog: limits.backlogBytes,
            written: { await session.delivered($0) }
        )
        if (try? await server.start(transport: transport)) != nil {
            // Ends with the client's input, a broken connection or the cancellation by `stop`.
            _ = await race(until: nil, on: clock, { try? await server.waitUntilFinished() })
        }

        let closure = await engine.closeSeat(seat)
        await session.finish()
        // In its own task: a cancelled one could not send, and `stop` cancels this one.
        await Task { [clock, limits] in
            _ = await race(until: clock.now + limits.closeTimeout, on: clock, {
                await transport.sendsEnded()
                var report = await session.undeliveredFields
                if case .closed(let unreleased) = closure, !unreleased.isEmpty { report["unreleased_input"] = unreleased.toolValue }
                guard !report.isEmpty else { return }
                report["event"] = "seat_closed"
                await transport.sendReport(report)
            })
        }.value
        await server.stop()
        return nil
    }

    private nonisolated func launchingApp(of peer: PeerToken) async -> Result<LaunchingApp, ConnectionRefusal> {
        let raced = await race(until: clock.now + limits.readTimeout, on: clock, { [peers] () -> Result<LaunchingApp, PeerRefusal> in
            do throws(PeerRefusal) { return .success(try await peers.launchingApp(of: peer)) } catch { return .failure(error) }
        })
        switch raced {
        case .value(let result): return result.mapError { .peer($0) }
        case .timedOut: return .failure(.peer(.launcherUnidentified))
        case .cancelled: return .failure(.hostStopping)
        }
    }

    private static func server(for session: SeatSession) async -> Server {
        let server = Server(
            info: Implementation(name: "polypointer", version: "0.1.0"), instructions: SeatTool.instructions,
            capabilities: Server.Capabilities(logging: .init(), tools: .init(listChanged: false))
        )
        for tool in SeatTool.allCases {
            await server.addTool(tool.definition) { arguments, _ in try await session.call(tool, arguments) }
        }
        return server
    }

    /// Tells the client why in one JSON-RPC error. A new socket has room for it, so this never
    /// waits. The client may have left; `accept` made sure that this raises no signal.
    private nonisolated func refuse(_ descriptor: Int32, _ refusal: ConnectionRefusal) {
        log.notice("connection refused: \(refusal.message, privacy: .public)")
        let line = #"{"error":{"code":-32000,"message":"\#(refusal.message)"},"id":null,"jsonrpc":"2.0"}"# + "\n"
        _ = Array(line.utf8).withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    }
}

/// Why a connection ended before it got a seat. The messages are fixed text without quotes.
private enum ConnectionRefusal: Error {
    case peer(PeerRefusal)
    case deniedByPerson, noAnswer, noFreeSeat, tooManyConnections, hostStopping

    var message: String {
        switch self {
        case .peer(.notTheRelay): "Only the signed Polypointer relay may connect."
        case .peer(.launcherExited): "The program that started the relay has exited."
        case .peer(.launcherUnidentified): "The program that started the relay could not be identified."
        case .deniedByPerson: "The person did not allow this program to connect."
        case .noAnswer: "The person did not answer the connection request."
        case .noFreeSeat: "All \(EngineLimits.maxSeats) seats are in use."
        case .tooManyConnections: "Too many connections are open."
        case .hostStopping: "Polypointer is closing."
        }
    }
}

/// Cuts off a client that stops reading, so its answers cannot pile up or hold its seat forever, and
/// says which messages were written.
private actor BoundedTransport: TransportWrapper {
    nonisolated let wrapped: any Transport
    private let clock: any EngineClock
    private let timeout: Duration
    private let backlog: Int
    private let written: @Sendable (Data) async -> Void
    private var unsent = 0
    private var waitingForSends: [CheckedContinuation<Void, Never>] = []

    init(
        _ wrapped: any Transport, clock: any EngineClock, timeout: Duration, backlog: Int,
        written: @escaping @Sendable (Data) async -> Void
    ) {
        self.wrapped = wrapped
        self.clock = clock
        self.timeout = timeout
        self.backlog = backlog
        self.written = written
    }

    /// Returns once no message is being sent.
    func sendsEnded() async {
        if unsent > 0 { await withCheckedContinuation { waitingForSends.append($0) } }
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        guard unsent == 0 || unsent + data.count <= backlog else {
            await wrapped.disconnect()
            throw MCPError.connectionClosed
        }
        unsent += data.count
        defer {
            unsent -= data.count
            if unsent == 0 {
                for waiter in waitingForSends { waiter.resume() }
                waitingForSends = []
            }
        }
        let deadline = clock.now + timeout
        let timer = Task { [clock, wrapped] in
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            await wrapped.disconnect()
        }
        defer { timer.cancel() }
        try await wrapped.send(data, options: options)
        await written(data)
    }

    /// The last message of a connection. The client may be gone, so a failure is expected.
    func sendReport(_ fields: [String: Value]) async {
        let message = LogMessageNotification.message(.init(level: .error, logger: "polypointer", data: .object(fields)))
        guard let data = try? JSONEncoder().encode(message) else { return }
        try? await send(data, options: TransportSendOptions())
    }
}
