import Darwin
import Foundation
import MCP
import SeatCore

/// One client's connection, bounded in both directions. It cuts off a client that stops reading, so
/// its answers cannot pile up or hold its seat forever, says which messages were written, and reads
/// the next message only while fewer than `unansweredLimit` requests wait for their answer.
///
/// It reads the socket itself, because the SDK's transport reads ahead without a limit. `wrapped`
/// only writes.
actor BoundedTransport: TransportWrapper {
    nonisolated let wrapped: any Transport
    private let socket: SocketLines
    private let clock: any EngineClock
    private let timeout: Duration
    private let backlog: Int
    private let unansweredLimit: Int
    private let written: @Sendable (Data) async -> Void

    private var unsent = 0
    private var sending = 0
    private var waitingForSends: [CheckedContinuation<Void, Never>] = []
    /// The ids of the requests in every message whose answer has not begun to be written. A batch is
    /// one message with one answer.
    private var unanswered: [Set<ID>] = []
    private var ended = false
    private var pause: CheckedContinuation<Void, Never>?

    init(
        _ wrapped: any Transport, reading descriptor: Int32, clock: any EngineClock, limits: SeatServerLimits,
        written: @escaping @Sendable (Data) async -> Void
    ) {
        self.wrapped = wrapped
        socket = SocketLines(descriptor, limit: limits.messageBytes)
        self.clock = clock
        timeout = limits.sendTimeout
        backlog = limits.backlogBytes
        unansweredLimit = limits.unansweredRequests
        self.written = written
    }

    // MARK: Reading

    /// The server iterates this once. Each step reads one message, and none is read ahead.
    func receive() async -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { try await self.next() }
    }

    var isPaused: Bool { pause != nil }

    private func next() async throws -> Data? {
        while true {
            while isFull, !ended { await waitForRoom() }
            guard !ended, let message = try await socket.next() else { return nil }
            let parts = Envelope.parts(of: message)
            guard parts.count > unansweredLimit else {
                note(parts)
                return message
            }
            await refuseBatch(parts)
        }
    }

    private func refuseBatch(_ parts: [Envelope]) async {
        let error: Value = [
            "code": -32600,
            "message": .string("A batch may hold at most \(unansweredLimit) messages. Nothing in this one was performed."),
        ]
        let answers = parts.compactMap { part in
            part.method == nil ? nil : part.id.map { Value.object(["jsonrpc": "2.0", "id": $0.value, "error": error]) }
        }
        let answer = answers.isEmpty ? Value.object(["jsonrpc": "2.0", "id": .null, "error": error]) : .array(answers)
        // A failed send ends the connection, which the next round of the caller sees.
        guard let data = try? JSONEncoder().encode(answer) else { return }
        try? await send(data, options: TransportSendOptions())
    }

    private var isFull: Bool { unanswered.reduce(sending) { $0 + $1.count } >= unansweredLimit }

    /// Nobody reads during a pause, so the end of the connection is watched for separately.
    private func waitForRoom() async {
        let watch = HangUpWatch(socket.descriptor) { [weak self] in Task { await self?.end() } }
        await withCheckedContinuation { pause = $0 }
        watch?.cancel()
    }

    private func end() {
        ended = true
        resumeReading()
    }

    private func resumeReading() {
        pause?.resume()
        pause = nil
    }

    private func note(_ parts: [Envelope]) {
        let requests = Set(parts.compactMap { $0.method == nil ? nil : $0.id })
        if !requests.isEmpty { unanswered.append(requests) }
        // The SDK sends no answer to a cancelled request, unless it is already being written.
        for part in parts where part.method == CancelledNotification.name {
            guard let id = part.cancelled, let index = unanswered.firstIndex(where: { $0.contains(id) }) else { continue }
            unanswered[index].remove(id)
            if unanswered[index].isEmpty { unanswered.remove(at: index) }
        }
    }

    // MARK: Writing

    /// Returns once no message is being sent.
    func sendsEnded() async {
        if sending > 0 { await withCheckedContinuation { waitingForSends.append($0) } }
    }

    func send(_ data: Data, options: TransportSendOptions) async throws {
        guard unsent == 0 || unsent + data.count <= backlog else {
            await disconnect()
            throw MCPError.connectionClosed
        }
        let answered = Set(Envelope.parts(of: data).compactMap { $0.method == nil ? $0.id : nil })
        if let index = unanswered.firstIndex(where: { !$0.isDisjoint(with: answered) }) { unanswered.remove(at: index) }
        unsent += data.count
        sending += 1
        defer { sendEnded(data.count) }
        let deadline = clock.now + timeout
        let timer = Task { [clock] in
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            await self.disconnect()
        }
        defer { timer.cancel() }
        try await wrapped.send(data, options: options)
        await written(data)
    }

    private func sendEnded(_ bytes: Int) {
        unsent -= bytes
        sending -= 1
        if !isFull { resumeReading() }
        guard sending == 0 else { return }
        for waiter in waitingForSends { waiter.resume() }
        waitingForSends = []
    }

    /// The last message of a connection. The client may be gone, so a failure is expected.
    func sendReport(_ fields: [String: Value]) async {
        let message = LogMessageNotification.message(.init(level: .error, logger: "polypointer", data: .object(fields)))
        guard let data = try? JSONEncoder().encode(message) else { return }
        try? await send(data, options: TransportSendOptions())
    }

    /// Returns once nothing uses the descriptor any more.
    func disconnect() async {
        end()
        await socket.close()
        await wrapped.disconnect()
    }
}

private extension ID {
    var value: Value {
        switch self {
        case .string(let text): .string(text)
        case .number(let number): .int(number)
        }
    }
}

/// The parts of a JSON-RPC message that tell which answer it asks for, is, or gives up.
private struct Envelope: Decodable {
    private enum Key: String, CodingKey { case id, method, params, requestId }

    let id: ID?
    let method: String?
    let cancelled: ID?

    init(from decoder: any Decoder) throws {
        let fields = try? decoder.container(keyedBy: Key.self)
        id = try? fields?.decode(ID.self, forKey: .id)
        method = try? fields?.decode(String.self, forKey: .method)
        cancelled = try? fields?.nestedContainer(keyedBy: Key.self, forKey: .params).decode(ID.self, forKey: .requestId)
    }

    static func parts(of message: Data) -> [Envelope] {
        let decoder = JSONDecoder()
        return (try? decoder.decode([Envelope].self, from: message)) ?? (try? decoder.decode(Envelope.self, from: message)).map { [$0] } ?? []
    }
}

/// Reads lines from a non-blocking socket, one each time it is asked.
private actor SocketLines {
    nonisolated let descriptor: Int32
    private let limit: Int
    private var chunk = [UInt8](repeating: 0, count: 64 * 1024)
    private var buffer: [UInt8] = []
    /// Where the next line starts, and how far the buffer was searched for its end.
    private var start = 0, searched = 0
    private var closed = false
    private var readable: (any DispatchSourceRead)?
    private var released: [CheckedContinuation<Void, Never>] = []

    init(_ descriptor: Int32, limit: Int) {
        self.descriptor = descriptor
        self.limit = limit
    }

    /// Nil at the end of the input or after `close`. Throws for a line above the limit.
    func next() async throws -> Data? {
        while !closed {
            if let line = try bufferedLine() { return line }
            let count = read(descriptor, &chunk, chunk.count)
            if count > 0 {
                buffer.removeFirst(start)
                searched -= start
                start = 0
                buffer += chunk[..<count]
            } else if count == 0 {
                return nil
            } else if errno == EWOULDBLOCK {
                await waitUntilReadable()
            } else if errno != EINTR {
                throw MCPError.transportError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
            }
        }
        return nil
    }

    /// Returns once the descriptor is no longer watched, so its owner may close it.
    func close() async {
        closed = true
        guard let readable else { return }
        readable.cancel()
        await withCheckedContinuation { released.append($0) }
    }

    private func bufferedLine() throws -> Data? {
        while let end = buffer[searched...].firstIndex(of: UInt8(ascii: "\n")) {
            let line = start..<end
            start = end + 1
            searched = start
            guard line.count <= limit else { throw tooLong }
            if !line.isEmpty { return Data(buffer[line]) }
        }
        searched = buffer.count
        guard buffer.count - start <= limit else { throw tooLong }
        return nil
    }

    private var tooLong: MCPError { .internalError("Message longer than \(limit) bytes") }

    private func waitUntilReadable() async {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor)
        readable = source
        await withCheckedContinuation { continuation in
            source.setEventHandler { source.cancel() }
            source.setCancelHandler { continuation.resume() }
            source.activate()
        }
        readable = nil
        for waiter in released { waiter.resume() }
        released = []
    }
}

/// Tells when the other end of a socket was closed, without reading from it. A client that only
/// ended its input can still read its answers and does not count.
private final class HangUpWatch: Sendable {
    private let source: any DispatchSourceRead

    init?(_ descriptor: Int32, _ hungUp: @escaping @Sendable () -> Void) {
        let queue = kqueue()
        guard queue >= 0 else { return nil }
        // EV_CLEAR reports each change once, so room for writing does not keep waking this up.
        var change = kevent(
            ident: UInt(descriptor), filter: Int16(EVFILT_WRITE), flags: UInt16(EV_ADD | EV_CLEAR), fflags: 0, data: 0, udata: nil
        )
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else {
            close(queue)
            return nil
        }
        source = DispatchSource.makeReadSource(fileDescriptor: queue)
        source.setEventHandler {
            var event = kevent()
            var now = timespec()
            if kevent(queue, nil, 0, &event, 1, &now) > 0, event.flags & UInt16(EV_EOF) != 0 { hungUp() }
        }
        source.setCancelHandler { close(queue) }
        source.activate()
    }

    func cancel() { source.cancel() }
}
