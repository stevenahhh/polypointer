import Foundation
import Network
import SeatCore
import Synchronization

protocol CDPSocketOpening: Sendable {
    /// Connects to the browser `pid`. `receive` gets every message and then `closed`.
    func open(
        _ endpoint: BrowserEndpoint, pid: Int32, until deadline: Moment,
        receive: @escaping @Sendable (CDPSocketEvent) -> Void
    ) async throws(CDPFailure) -> any CDPSocket
}

struct LoopbackSocketOpener: CDPSocketOpening {
    let clock: any EngineClock

    func open(
        _ endpoint: BrowserEndpoint, pid: Int32, until deadline: Moment,
        receive: @escaping @Sendable (CDPSocketEvent) -> Void
    ) async throws(CDPFailure) -> any CDPSocket {
        guard endpoint.isServed(by: pid) else { throw .notSent }
        let socket = LoopbackSocket(endpoint, receive: receive)
        let timer = Task.detached { [clock] in
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            socket.close()
        }
        defer { timer.cancel() }
        // Asked again once connected: the port may have changed hands in between.
        guard await socket.connect(), endpoint.isServed(by: pid) else {
            socket.close()
            throw .notSent
        }
        return socket
    }
}

/// A WebSocket that can only reach this Mac.
private final class LoopbackSocket: CDPSocket {
    private let connection: NWConnection
    private let receive: @Sendable (CDPSocketEvent) -> Void
    private let queue = DispatchQueue(label: "polypointer.cdp-socket", qos: .userInitiated)
    private let hasEnded = Mutex(false)

    init(_ endpoint: BrowserEndpoint, receive: @escaping @Sendable (CDPSocketEvent) -> Void) {
        let options = NWProtocolWebSocket.Options()
        options.maximumMessageSize = CDPConnection.maxIncomingBytes
        options.autoReplyPing = true
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        parameters.requiredInterfaceType = .loopback
        parameters.preferNoProxies = true
        connection = NWConnection(to: .url(endpoint.url), using: parameters)
        self.receive = receive
    }

    /// False when it could not connect or was closed first.
    func connect() async -> Bool {
        let (states, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                continuation.yield(true)
                readNext()
            case .waiting, .failed:
                continuation.yield(false)
                close()
            case .cancelled:
                continuation.yield(false)
                end()
            default: break
            }
        }
        connection.start(queue: queue)
        for await isReady in states { return isReady }
        return false
    }

    func send(_ message: Data) {
        let context = NWConnection.ContentContext(
            identifier: "command", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
        )
        connection.send(content: message, contentContext: context, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.close() }
        })
    }

    func close() { connection.cancel() }

    private func readNext() {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            let frame = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            guard error == nil, let frame, frame.opcode != .close else { return close() }
            if let data, frame.opcode == .text { receive(.message(data)) }
            readNext()
        }
    }

    /// The state handler holds the socket until the connection has ended.
    private func end() {
        connection.stateUpdateHandler = nil
        let isFirst = hasEnded.withLock { hasEnded in
            defer { hasEnded = true }
            return !hasEnded
        }
        if isFirst { receive(.closed) }
    }
}
