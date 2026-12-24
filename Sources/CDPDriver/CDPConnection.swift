import Foundation
import SeatCore
import Synchronization

/// Why a command has no result.
enum CDPFailure: Error, Hashable, Sendable {
    /// It never left this process, or its session had ended, so it did nothing.
    case notSent
    /// The browser does not know the command, so it did nothing.
    case unknownCommand
    /// The browser refused the parameters, so it did nothing.
    case invalidParameters
    /// The document that the command was for is gone.
    case documentGone
    /// The browser answered with another error. The command may have taken effect.
    case failed
    /// No answer in time, or the caller stopped waiting. The command may still take effect.
    case noAnswer
    /// The page closed or crashed, or the connection ended, after the command was sent.
    case targetGone

    var didNothing: Bool {
        switch self {
        case .notSent, .unknownCommand, .invalidParameters: true
        case .documentGone, .failed, .noAnswer, .targetGone: false
        }
    }
}

/// One WebSocket. It delivers messages one after the other and `closed` once, as the last one.
protocol CDPSocket: Sendable {
    /// Queues the message in call order and returns at once.
    func send(_ message: Data)
    func close()
}

enum CDPSocketEvent: Sendable {
    case message(Data)
    case closed
}

/// A command that was queued. Its answer is read once.
struct CDPCall: Sendable {
    fileprivate let id: Int
    fileprivate let answers: AsyncStream<Result<JSONValue, CDPFailure>>
}

/// Commands and answers over one socket. Every wait is bounded by a deadline, by the end of the
/// connection or by the end of the page, and an answer counts only for the command and the session
/// it belongs to: one that comes late, twice or for another request is dropped.
final class CDPConnection: Sendable {
    static let maxOutgoingBytes = 4 << 20
    /// Larger than any answer the driver asks for. A page can make Chrome send more, for example
    /// with a huge drag payload; that ends this connection, which serves this page only.
    static let maxIncomingBytes = 16 << 20

    private struct Pending {
        let session: String?
        let answer: AsyncStream<Result<JSONValue, CDPFailure>>.Continuation
    }

    private struct State {
        var socket: (any CDPSocket)?
        var isClosed = false
        var lastID = 0
        var pending: [Int: Pending] = [:]
        var goneSessions: Set<String> = []
        var drags: [String: AsyncStream<JSONValue>.Continuation] = [:]
    }

    private let clock: any EngineClock
    private let state = Mutex(State())

    init(clock: any EngineClock) { self.clock = clock }

    var isOpen: Bool { state.withLock { $0.socket != nil && !$0.isClosed } }

    func start(on socket: any CDPSocket) {
        let isClosed = state.withLock { state in
            if !state.isClosed { state.socket = socket }
            return state.isClosed
        }
        if isClosed { socket.close() }
    }

    func close() {
        end()?.close()
    }

    func receive(_ event: CDPSocketEvent) {
        switch event {
        case .closed: end()
        case .message(let data):
            // One bad message ends nothing: whoever waits for it meets their own deadline.
            guard data.count <= Self.maxIncomingBytes, let message = JSONValue(parsing: data) else { return }
            if let id = message["id"]?.int { answer(id, message) } else { handleEvent(message) }
        }
    }

    // MARK: Commands

    /// Queues a command. The order of calls is the order in which the browser gets them. It never
    /// blocks, so it may run under a lock.
    func send(_ method: String, _ params: JSONValue = [:], session: String? = nil) -> CDPCall {
        let (answers, continuation) = AsyncStream.makeStream(
            of: Result<JSONValue, CDPFailure>.self, bufferingPolicy: .bufferingOldest(1)
        )
        let id = state.withLock { state in
            state.lastID += 1
            let id = state.lastID
            var message: [String: JSONValue] = ["id": .number(Double(id)), "method": .string(method), "params": params]
            if let session { message["sessionId"] = .string(session) }
            guard let socket = state.socket, !state.isClosed, session.map({ !state.goneSessions.contains($0) }) ?? true,
                  let data = JSONValue.object(message).encoded, data.count <= Self.maxOutgoingBytes
            else {
                continuation.yield(.failure(.notSent))
                return id
            }
            state.pending[id] = Pending(session: session, answer: continuation)
            socket.send(data)
            return id
        }
        return CDPCall(id: id, answers: answers)
    }

    /// Without a deadline it waits until the browser answers or the page is gone.
    func answer(to call: CDPCall, until deadline: Moment?) async throws(CDPFailure) -> JSONValue {
        let timer = deadline.map { deadline in
            Task.detached { [self, clock] in
                guard (try? await clock.sleep(until: deadline)) != nil else { return }
                settle(call.id, .failure(.noAnswer))
            }
        }
        defer { timer?.cancel() }
        for await result in call.answers { return try result.get() }
        settle(call.id, .failure(.noAnswer))
        throw .noAnswer
    }

    func call(
        _ method: String, _ params: JSONValue = [:], session: String? = nil, until deadline: Moment
    ) async throws(CDPFailure) -> JSONValue {
        try await answer(to: send(method, params, session: session), until: deadline)
    }

    /// The payload of the next drag that starts in the page. Subscribe before the first mouse event.
    func nextDrag(in session: String) -> AsyncStream<JSONValue> {
        let (drags, continuation) = AsyncStream.makeStream(of: JSONValue.self, bufferingPolicy: .bufferingOldest(1))
        let isLive = state.withLock { state in
            state.drags.updateValue(continuation, forKey: session)?.finish()
            return !state.isClosed && !state.goneSessions.contains(session)
        }
        if !isLive { continuation.finish() }
        return drags
    }

    /// Nil when no drag started before the deadline or when the page is gone.
    func first(of drags: AsyncStream<JSONValue>, in session: String, until deadline: Moment) async -> JSONValue? {
        let timer = Task.detached { [self, clock] in
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            state.withLock { $0.drags.removeValue(forKey: session) }?.finish()
        }
        defer { timer.cancel() }
        for await data in drags { return data }
        return nil
    }

    // MARK: Messages

    private func answer(_ id: Int, _ message: JSONValue) {
        let isExpected = state.withLock { state in
            state.pending[id].map { $0.session == message["sessionId"]?.string } ?? false
        }
        guard isExpected else { return }
        if let error = message["error"] {
            settle(id, .failure(Self.failure(error)))
        } else {
            settle(id, .success(message["result"] ?? [:]))
        }
    }

    private static func failure(_ error: JSONValue) -> CDPFailure {
        switch error["code"]?.int {
        case -32601: return .unknownCommand
        case -32602: return .invalidParameters
        case -32001: return .notSent
        default:
            let text = error["message"]?.string ?? ""
            let isDocumentGone = [
                "Cannot find context", "context was destroyed", "Invalid remote object id", "target navigated",
            ].contains(where: text.contains)
            return isDocumentGone ? .documentGone : .failed
        }
    }

    private func handleEvent(_ message: JSONValue) {
        switch message["method"]?.string {
        case "Input.dragIntercepted":
            guard let session = message["sessionId"]?.string, let data = message["params"]?["data"] else { return }
            _ = state.withLock { $0.drags[session] }?.yield(data)
        case "Inspector.targetCrashed", "Inspector.detached":
            message["sessionId"]?.string.map(sessionEnded)
        case "Target.detachedFromTarget":
            message["params"]?["sessionId"]?.string.map(sessionEnded)
        default:
            return
        }
    }

    private func settle(_ id: Int, _ result: Result<JSONValue, CDPFailure>) {
        _ = state.withLock { $0.pending.removeValue(forKey: id) }?.answer.yield(result)
    }

    private func sessionEnded(_ session: String) {
        let (pending, drag) = state.withLock { state in
            state.goneSessions.insert(session)
            let ended = state.pending.filter { $0.value.session == session }
            for id in ended.keys { state.pending[id] = nil }
            return (Array(ended.values), state.drags.removeValue(forKey: session))
        }
        for call in pending { call.answer.yield(.failure(.targetGone)) }
        drag?.finish()
    }

    @discardableResult
    private func end() -> (any CDPSocket)? {
        let (socket, pending, drags) = state.withLock { state in
            state.isClosed = true
            defer {
                state.socket = nil
                state.pending = [:]
                state.drags = [:]
            }
            return (state.socket, Array(state.pending.values), Array(state.drags.values))
        }
        for call in pending { call.answer.yield(.failure(.targetGone)) }
        for drag in drags { drag.finish() }
        return socket
    }

    func isLive(_ session: String) -> Bool {
        state.withLock { $0.socket != nil && !$0.isClosed && !$0.goneSessions.contains(session) }
    }
}
