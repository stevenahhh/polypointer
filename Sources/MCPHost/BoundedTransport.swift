import Foundation
import MCP
import SeatCore

/// One client's connection, bounded in both directions. It cuts off a client that stops reading, so
/// its answers cannot pile up or hold its seat forever, and says which messages were written.
///
/// It always reads, whatever is open, so that it hears a cancellation and the end of the input at
/// once. What it holds back is the start of new messages: they wait in `held` while
/// `unansweredLimit` requests are open. Only when `heldLimit` bytes wait does it stop reading, and
/// then it still notices the end of the input; a cancellation behind those bytes has to wait.
///
/// It reads the socket itself, because the SDK's transport reads ahead without a limit. `wrapped`
/// only writes.
actor BoundedTransport: TransportWrapper {
    /// A message that has not started.
    private struct Held {
        var message: Data
        var requests: Set<ID> = []
        /// `message` is not from the client but the answer that refuses what it sent.
        var isRefusal = false

        /// The bookkeeping counts too, or many tiny messages would cost far more than the limit.
        var cost: Int { message.count + 256 }
    }

    /// A message whose answer has not begun to be written. A batch is one message with one answer.
    private struct Open {
        var requests: Set<ID>
        /// The window that was leased when the message started.
        let window: WindowRef?
    }

    /// Longer ids are refused: the SDK drops error answers that are too large, and this connection
    /// would then wait for them forever.
    static let longestID = 1024

    nonisolated let wrapped: any Transport
    private let socket: SocketLines
    private let clock: any EngineClock
    private let timeout: Duration
    private let backlog: Int
    private let unansweredLimit: Int
    private let heldLimit: Int
    private let leasedWindow: @Sendable () async -> WindowRef?
    private let written: @Sendable (Data) async -> Void

    private var unsent = 0
    private var sending = 0
    private var refusing = 0
    private var waitingForSends: [CheckedContinuation<Void, Never>] = []
    private var unanswered: [Open] = []
    private var held: [Held] = []
    private var heldCost = 0
    /// Cancellations of open requests. They overtake everything that is held.
    private var urgent: [Data] = []

    private var reader: Task<Void, Never>?
    private var inputEnded = false
    private var failure: (any Error)?
    /// The server waits for a message that may start.
    private var serverWaits: CheckedContinuation<Void, Never>?
    /// The reader waits for `held` to shrink.
    private var readerWaits: CheckedContinuation<Void, Never>?

    init(
        _ wrapped: any Transport, reading descriptor: Int32, clock: any EngineClock, limits: SeatServerLimits,
        leasedWindow: @escaping @Sendable () async -> WindowRef?, written: @escaping @Sendable (Data) async -> Void
    ) {
        self.wrapped = wrapped
        socket = SocketLines(descriptor, limit: limits.messageBytes)
        self.clock = clock
        timeout = limits.sendTimeout
        backlog = limits.backlogBytes
        unansweredLimit = limits.unansweredRequests
        heldLimit = limits.heldBytes
        self.leasedWindow = leasedWindow
        self.written = written
    }

    // MARK: Reading

    /// The server iterates this once.
    func receive() async -> AsyncThrowingStream<Data, any Error> {
        if reader == nil { reader = Task { await self.readAll() } }
        return AsyncThrowingStream { try await self.next() }
    }

    /// Whether messages wait for others to be answered.
    var isHolding: Bool { serverWaits != nil && !held.isEmpty }

    var isReading: Bool { !inputEnded && readerWaits == nil }

    private func readAll() async {
        do {
            // Checked again after the read: nothing may start once the connection was cut.
            while !inputEnded, let message = try await socket.next(), !inputEnded {
                take(message)
                if heldCost >= heldLimit { await waitForSpace() }
            }
        } catch {
            failure = error
        }
        inputDidEnd()
    }

    /// Nobody reads meanwhile, so the end of the input is watched for separately.
    private func waitForSpace() async {
        let watch = EndOfInputWatch(socket.descriptor) { [weak self] in Task { await self?.inputDidEnd() } }
        while heldCost >= heldLimit, !inputEnded { await withCheckedContinuation { readerWaits = $0 } }
        watch?.cancel()
    }

    private func inputDidEnd() {
        inputEnded = true
        Self.resume(&readerWaits)
        Self.resume(&serverWaits)
    }

    private static func resume(_ waiter: inout CheckedContinuation<Void, Never>?) {
        waiter?.resume()
        waiter = nil
    }

    /// The next message for the server. After the end of the input it still gets what may start
    /// without waiting; the rest never starts.
    private func next() async throws -> Data? {
        while true {
            if !urgent.isEmpty { return urgent.removeFirst() }
            let window = held.isEmpty || isFull ? nil : await leasedWindow()
            if let message = startHeld(in: window) { return message }
            if inputEnded {
                if let failure { throw failure }
                return nil
            }
            await withCheckedContinuation { serverWaits = $0 }
        }
    }

    private var isFull: Bool { unanswered.reduce(sending + refusing) { $0 + $1.requests.count } >= unansweredLimit }

    /// The window that was leased when this open request started. Messages start in the order the
    /// client sent them, but the server runs each request in a task of its own, so a later one can
    /// overtake it. What the seat holds when a call runs says nothing about what the call is for.
    func window(of request: ID) -> WindowRef? { unanswered.first { $0.requests.contains(request) }?.window }

    private func startHeld(in window: WindowRef?) -> Data? {
        while !isFull, !held.isEmpty {
            let first = removeHeld(at: 0)
            if first.isRefusal {
                refuse(with: first.message)
            } else {
                if !first.requests.isEmpty { unanswered.append(Open(requests: first.requests, window: window)) }
                return first.message
            }
        }
        return nil
    }

    private func hold(_ message: Held) {
        held.append(message)
        heldCost += message.cost
        Self.resume(&serverWaits)
    }

    private func removeHeld(at index: Int) -> Held {
        let message = held.remove(at: index)
        heldCost -= message.cost
        if heldCost < heldLimit { Self.resume(&readerWaits) }
        return message
    }

    private func take(_ message: Data) {
        let parts = Envelope.parts(of: message)
        guard parts.count <= unansweredLimit else {
            refuse(parts, "A batch may hold at most \(unansweredLimit) messages. Nothing in this one was performed.")
            return
        }
        guard !parts.contains(where: { $0.hasLongID }) else {
            refuse(parts, "An id may have at most \(Self.longestID) bytes. Nothing was performed.")
            return
        }
        let own = Set(parts.compactMap(\.request))
        var rest: Data? = message
        for part in parts {
            guard let id = part.cancelled else { continue }
            rest = rest.flatMap { Envelope.removing(from: $0) { $0.cancelled == id || $0.request == id } }
            if !own.contains(id) { cancel(id) }
        }
        guard let rest else { return }
        hold(Held(message: rest, requests: own.subtracting(parts.compactMap(\.cancelled))))
    }

    /// An open request is cancelled by the server. One that has not started never starts. The SDK
    /// ignores a cancellation of any other request, so it goes no further.
    private func cancel(_ id: ID) {
        if let index = unanswered.firstIndex(where: { $0.requests.contains(id) }) {
            // The SDK sends no answer to a cancelled request, unless it is already being written.
            unanswered[index].requests.remove(id)
            if unanswered[index].requests.isEmpty { unanswered.remove(at: index) }
            let message: Value = [
                "jsonrpc": "2.0", "method": .string(CancelledNotification.name), "params": ["requestId": id.value],
            ]
            if let data = try? JSONEncoder().encode(message) { urgent.append(data) }
            Self.resume(&serverWaits)
        } else if let index = held.firstIndex(where: { $0.requests.contains(id) }) {
            var message = removeHeld(at: index)
            guard let rest = Envelope.removing(from: message.message, where: { $0.request == id }) else { return }
            message.message = rest
            message.requests.remove(id)
            held.insert(message, at: index)
            heldCost += message.cost
        }
    }

    /// Queued like any message, so that refusals cannot pile up for a client that does not read.
    private func refuse(_ parts: [Envelope], _ reason: String) {
        let error: Value = ["code": -32600, "message": .string(reason)]
        let answers = parts.compactMap { part in
            part.request.map { Value.object(["jsonrpc": "2.0", "id": $0.value, "error": error]) }
        }
        let answer: Value = switch answers.count {
        case 0: ["jsonrpc": "2.0", "id": .null, "error": error]
        case 1 where parts.count == 1: answers[0]
        default: .array(answers)
        }
        guard let data = try? JSONEncoder().encode(answer) else { return }
        hold(Held(message: data, isRefusal: true))
    }

    private func refuse(with answer: Data) {
        refusing += 1
        Task {
            // A failed send ends the connection.
            try? await self.send(answer, options: TransportSendOptions())
            self.refusing -= 1
            Self.resume(&self.serverWaits)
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
        let answered = Set(Envelope.parts(of: data).compactMap(\.answer))
        if let index = unanswered.firstIndex(where: { !$0.requests.isDisjoint(with: answered) }) { unanswered.remove(at: index) }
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
        Self.resume(&serverWaits)
        guard sending == 0 else { return }
        for waiter in waitingForSends { waiter.resume() }
        waitingForSends = []
    }

    /// The last message of a connection. False when it was not written, for example because the client
    /// is gone.
    func sendReport(_ fields: [String: Value]) async -> Bool {
        let message = LogMessageNotification.message(.init(level: .error, logger: "polypointer", data: .object(fields)))
        guard let data = try? JSONEncoder().encode(message) else { return false }
        return (try? await send(data, options: TransportSendOptions())) != nil
    }

    /// Tells the relay that the client was told everything.
    func sendEnd() async { try? await send(Data([RelaySocket.everythingTold]), options: TransportSendOptions()) }

    /// Returns once nothing uses the descriptor any more.
    func disconnect() async {
        held = []
        heldCost = 0
        urgent = []
        inputDidEnd()
        await socket.close()
        await reader?.value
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
