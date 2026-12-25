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
    /// How long one message may take to reach a client before the client counts as stuck. Like
    /// `closeTimeout` it counts only time in which the Mac is awake, since a client cannot read while it sleeps.
    public var sendTimeout: Duration = .seconds(30)
    /// How long a closing connection may take to tell its client what is still untold. Together with
    /// the engine's release timeout it must stay below the time the relay waits for the end.
    public var closeTimeout: Duration = .seconds(5)
    public var messageBytes = 1 << 20
    /// Unsent bytes one client may let pile up.
    public var backlogBytes = 64 << 20
    public var concurrentCalls = 8
    /// Requests of one client that may wait for their answer, which includes answers still being
    /// written. While this many wait, no further message of that client starts. The server goes on
    /// reading, so a cancellation of an open or a waiting request and the end of the input act at
    /// once. Keep it above `concurrentCalls` plus `subscriptionStreams`.
    ///
    /// It also limits the messages in one batch. Only protocol 2025-03-26 has batches; it says that
    /// a server must support receiving them and names no size. So every request of a larger batch
    /// is answered, with an error, and nothing in it is performed.
    public var unansweredRequests = 64
    /// Bytes of one client's messages that may wait to start, counted with 256 more for each. At
    /// this size the server stops reading until some of them started, so the client's writes block.
    /// Nothing is dropped, and the end of the input still acts at once: what has not started then
    /// never does. A cancellation, however, is not seen before the messages in front of it are read.
    /// The instructions tell clients so. One that never reads is cut off after `sendTimeout`.
    public var heldBytes = 1 << 20
    /// Connections in any state, including those that wait for the human.
    public var connections = 16

    /// Streams of `subscriptions/listen`, which stay unanswered for as long as they are open. This
    /// server never has anything to send on them.
    static let subscriptionStreams = 8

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

    private struct Connection {
        let task: Task<Void, Never>
        /// The app behind it, once that is known.
        var app: LaunchIdentity?
    }

    private let engine: SeatEngine
    private let denyList: LeaseDenyList
    private let windows: any WindowListing
    private let observer: any WindowObserving
    private let peers: any PeerVerifying
    private let approvals: LaunchApprovals
    private let clock: any EngineClock
    private let awakeClock: any EngineClock
    private let limits: SeatServerLimits
    private let connectionsChanged: @Sendable (Int) -> Void
    private let log = os.Logger(subsystem: "local.polypointer.app", category: "mcp")

    private var phase = Phase.idle
    private var connections: [UInt64: Connection] = [:]
    private var nextConnection: UInt64 = 0

    /// `connectionsChanged` hears the number of open connections after every change, on the actor of the server.
    /// `denyList` must be the one the engine was made with. The server only asks it; nobody can
    /// change it. Windows it denies do not exist for an agent.
    public init(
        engine: SeatEngine, denyList: LeaseDenyList, windows: any WindowListing, observer: any WindowObserving, peers: any PeerVerifying,
        prompt: any LaunchPrompt, clock: any EngineClock = SystemEngineClock(), awakeClock: any EngineClock = AwakeClock(),
        limits: SeatServerLimits = SeatServerLimits(), connectionsChanged: @escaping @Sendable (Int) -> Void = { _ in }
    ) {
        self.engine = engine
        self.denyList = denyList
        self.windows = windows
        self.observer = observer
        self.peers = peers
        self.clock = clock
        self.awakeClock = awakeClock
        self.limits = limits
        self.connectionsChanged = connectionsChanged
        approvals = LaunchApprovals(prompt: prompt, clock: clock, timeout: limits.promptTimeout)
    }

    /// What the person decided about the apps that asked, all of it after every change. For one reader.
    public nonisolated var decisions: AsyncStream<[LaunchDecision]> { approvals.changes }

    /// The app may not connect any more, until `forget`. Its seats close, and its clients hear of it as when the
    /// server stops.
    public func deny(_ app: LaunchIdentity) async {
        await approvals.deny(app)
        for connection in connections.values where connection.app == app { connection.task.cancel() }
    }

    /// The next connection of the app asks the person again.
    public func forget(_ app: LaunchIdentity) async { await approvals.forget(app) }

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
        for connection in open { connection.task.cancel() }
        for connection in open { await connection.task.value }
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
        connections[id] = Connection(task: Task {
            if let refusal = await self.serve(descriptor, id) { self.refuse(descriptor, refusal) }
            close(descriptor)
            self.connections[id] = nil
            self.connectionsChanged(self.connections.count)
        })
        connectionsChanged(connections.count)
    }

    private func identify(_ id: UInt64, as app: LaunchIdentity) { connections[id]?.app = app }

    /// Why a connection was cancelled.
    private var cancellation: ConnectionRefusal {
        if case .listening = phase { .deniedByPerson } else { .hostStopping }
    }

    /// Runs one connection to its end, or returns why it was refused before it got a seat.
    private nonisolated func serve(_ descriptor: Int32, _ id: UInt64) async -> ConnectionRefusal? {
        guard let peer = PeerToken(socket: descriptor) else { return .peer(.notTheRelay) }
        let app: LaunchingApp
        switch await launchingApp(of: peer) {
        case .success(let found): app = found
        case .failure(let refusal): return refusal
        }
        // Before the answer is known, so taking it back finds this connection too.
        await identify(id, as: app.identity)
        switch await approvals.answer(for: app) {
        case .approved: break
        case .denied: return .deniedByPerson
        case .unanswered: return .noAnswer
        case .onHold: return .onHold
        }
        // The question can stay open for a minute; the peer and its parent must still be the same.
        guard PeerToken(socket: descriptor) == peer else { return .peer(.notTheRelay) }
        switch await launchingApp(of: peer) {
        case .success(app): break
        case .success: return .peer(.launcherChanged)
        case .failure(let refusal): return refusal
        }
        guard !Task.isCancelled else { return await cancellation }

        let seat: SeatID
        do throws(SeatError) { seat = try await engine.openSeat() } catch { return .noFreeSeat }
        let session = SeatSession(
            seat: seat, engine: engine, denyList: denyList, windows: windows, observer: observer, clock: clock, limits: limits
        )
        // The SDK's transport only writes here; `BoundedTransport` reads.
        let noInput = open("/dev/null", O_RDONLY | O_CLOEXEC)
        defer { close(noInput) }
        let transport = BoundedTransport(
            StdioTransport(input: FileDescriptor(rawValue: noInput), output: FileDescriptor(rawValue: descriptor)),
            reading: descriptor, clock: awakeClock, limits: limits, leasedWindow: { [engine] in await engine.leasedWindow(for: seat) },
            written: { await session.delivered($0) }
        )
        let server = await Self.server(for: session, over: transport)
        if (try? await server.start(transport: transport)) != nil {
            // Ends with the client's input, a broken connection or the cancellation by `stop`.
            _ = await race(until: nil, on: clock, { try? await server.waitUntilFinished() })
        }

        let closure = await engine.closeSeat(seat)
        await session.finish()
        // In its own task: a cancelled one could not send, and `stop` cancels this one.
        await Task { [awakeClock, limits] in
            _ = await race(until: awakeClock.now + limits.closeTimeout, on: awakeClock, {
                await transport.sendsEnded()
                var report = await session.undeliveredFields
                if case .closed(let unreleased) = closure, !unreleased.isEmpty { report["unreleased_input"] = unreleased.toolValue }
                if !report.isEmpty {
                    report["event"] = "seat_closed"
                    guard await transport.sendReport(report) else { return }
                }
                if await session.undeliveredFields.isEmpty { await transport.sendEnd() }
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
        case .cancelled: return .failure(await cancellation)
        }
    }

    private static func server(for session: SeatSession, over transport: BoundedTransport) async -> Server {
        let server = Server(
            info: Implementation(name: "polypointer", version: "0.1.0"), instructions: SeatTool.instructions,
            capabilities: Server.Capabilities(logging: .init(), tools: .init(listChanged: false)),
            configuration: Server.Configuration(maximumSubscriptionStreams: SeatServerLimits.subscriptionStreams)
        )
        for tool in SeatTool.allCases {
            await server.addTool(tool.definition) { arguments, context in
                try await session.call(tool, arguments, in: transport.window(of: context.requestID))
            }
        }
        return server
    }

    /// Tells the client why in one JSON-RPC error. A new socket has room for it, so this never
    /// waits. The client may have left; `accept` made sure that this raises no signal.
    private nonisolated func refuse(_ descriptor: Int32, _ refusal: ConnectionRefusal) {
        log.notice("connection refused: \(refusal.message, privacy: .public)")
        let line = #"{"error":{"code":-32000,"message":"\#(refusal.message)"},"id":null,"jsonrpc":"2.0"}"# + "\n"
            + String(UnicodeScalar(RelaySocket.everythingTold)) + "\n"
        _ = Array(line.utf8).withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    }
}

/// Why a connection ended before it got a seat. The messages are fixed text without quotes.
private enum ConnectionRefusal: Error {
    case peer(PeerRefusal)
    case deniedByPerson, noAnswer, onHold, noFreeSeat, tooManyConnections, hostStopping

    var message: String {
        switch self {
        case .peer(.notTheRelay): "Only the signed Polypointer relay may connect."
        case .peer(.relayNotHardened): "Other programs could change this copy of the Polypointer relay. Install Polypointer again."
        case .peer(.launcherExited): "The program that started the relay has exited."
        case .peer(.launcherChanged): "The program that started the relay has become another program."
        case .peer(.launcherUnidentified): "The program that started the relay could not be identified."
        case .deniedByPerson: "The person did not allow this program to connect."
        case .noAnswer: "The person did not answer the connection request in time."
        case .onHold:
            "The person was not asked, because this program or others asked recently. Wait before you connect again. The person can choose this program in the Polypointer menu, under the connection requests on hold."
        case .noFreeSeat: "All \(EngineLimits.maxSeats) seats are in use."
        case .tooManyConnections: "Too many connections are open."
        case .hostStopping: "Polypointer is closing."
        }
    }
}
