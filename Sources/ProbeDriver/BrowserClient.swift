import Foundation
import Network

struct BrowserMessage: @unchecked Sendable {
    let fields: [String: Any]

    var method: String? { fields["method"] as? String }
    var session: String? { fields["sessionId"] as? String }
    var params: [String: Any] { fields["params"] as? [String: Any] ?? [:] }
    var result: [String: Any] { fields["result"] as? [String: Any] ?? [:] }
}

enum BrowserProbeError: Error, CustomStringConvertible {
    case launch(String)
    case noEndpoint
    case disconnected
    case unanswered(String)
    case refused(String, String)
    case unexpected(String)

    var description: String {
        switch self {
        case .launch(let detail): "cannot launch the browser: \(detail)"
        case .noEndpoint: "the browser did not open its debugging port in time"
        case .disconnected: "the connection to the browser ended"
        case .unanswered(let what): "the browser did not answer in time: \(what)"
        case .refused(let what, let message): "the browser refused \(what): \(message)"
        case .unexpected(let detail): detail
        }
    }
}

/// A small DevTools protocol client for the gate. It is separate from CDPDriver on purpose: the gate
/// decides whether that driver may drag, so it must not measure with the driver's own code.
@MainActor
final class BrowserClient {
    private let connection: NWConnection
    private var messages: [BrowserMessage] = []
    private var waiters: [Waiter] = []
    private var lastID = 0
    private var ended = false

    private final class Waiter {
        let from: Int
        let matches: (BrowserMessage) -> Bool
        var continuation: CheckedContinuation<BrowserMessage?, Never>?

        init(from: Int, matches: @escaping (BrowserMessage) -> Bool) {
            self.from = from
            self.matches = matches
        }
    }

    /// `endpoint` is what the browser wrote into its profile: the port and the path.
    init(endpoint: (port: UInt16, path: String)) {
        let options = NWProtocolWebSocket.Options()
        options.maximumMessageSize = 4 << 20
        options.autoReplyPing = true
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.preferNoProxies = true
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        connection = NWConnection(to: .url(URL(string: "ws://127.0.0.1:\(endpoint.port)\(endpoint.path)")!), using: parameters)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .waiting, .failed, .cancelled: MainActor.assumeIsolated { self?.end() }
            default: break
            }
        }
        connection.start(queue: .main)
        receiveNext()
    }

    func disconnect() { connection.cancel() }

    var mark: Int { messages.count }

    /// The first message so far that matches.
    func received(_ matches: (BrowserMessage) -> Bool) -> BrowserMessage? { messages.first(where: matches) }

    /// The first message at or after `from` that matches, or nil after `timeout` or when the connection ended.
    func first(from: Int, timeout: Double, _ matches: @escaping (BrowserMessage) -> Bool) async -> BrowserMessage? {
        if let found = messages[min(from, messages.count)...].first(where: matches) { return found }
        guard !ended else { return nil }
        let waiter = Waiter(from: from, matches: matches)
        return await withCheckedContinuation { continuation in
            waiter.continuation = continuation
            waiters.append(waiter)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                MainActor.assumeIsolated { self?.resolve(waiter, with: nil) }
            }
        }
    }

    @discardableResult
    func call(
        _ method: String, _ params: [String: Any] = [:], session: String? = nil, timeout: Double = 5
    ) async throws -> [String: Any] {
        let from = mark
        let id = send(method, params, session: session)
        guard let answer = await first(from: from, timeout: timeout, { $0.fields["id"] as? Int == id }) else {
            throw ended ? BrowserProbeError.disconnected : .unanswered(method)
        }
        if let error = answer.fields["error"] as? [String: Any] {
            throw BrowserProbeError.refused(method, error["message"] as? String ?? "no reason given")
        }
        return answer.result
    }

    /// Sends without waiting, also on the way out of the process.
    @discardableResult
    func send(_ method: String, _ params: [String: Any] = [:], session: String? = nil) -> Int {
        lastID += 1
        var message: [String: Any] = ["id": lastID, "method": method, "params": params]
        if let session { message["sessionId"] = session }
        let context = NWConnection.ContentContext(
            identifier: "command", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(
            content: try! JSONSerialization.data(withJSONObject: message), contentContext: context, completion: .idempotent)
        return lastID
    }

    /// The value of a script in the world of the page; a promise is awaited.
    func evaluate(_ script: String, session: String, timeout: Double = 5) async throws -> Any? {
        let answer = try await call(
            "Runtime.evaluate", ["expression": script, "awaitPromise": true, "returnByValue": true], session: session, timeout: timeout)
        if let problem = answer["exceptionDetails"] as? [String: Any] {
            throw BrowserProbeError.refused("a script of the test page", problem["text"] as? String ?? "exception")
        }
        return (answer["result"] as? [String: Any])?["value"]
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] data, context, _, error in
            MainActor.assumeIsolated {
                guard let self, !self.ended else { return }
                guard error == nil, context != nil else { return self.end() }
                if let data, let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    self.append(BrowserMessage(fields: fields))
                }
                self.receiveNext()
            }
        }
    }

    private func append(_ message: BrowserMessage) {
        messages.append(message)
        for waiter in waiters where messages.count > waiter.from && waiter.matches(message) { resolve(waiter, with: message) }
    }

    private func end() {
        guard !ended else { return }
        ended = true
        for waiter in waiters { resolve(waiter, with: nil) }
        connection.cancel()
    }

    private func resolve(_ waiter: Waiter, with message: BrowserMessage?) {
        guard let continuation = waiter.continuation else { return }
        waiter.continuation = nil
        waiters.removeAll { $0 === waiter }
        continuation.resume(returning: message)
    }
}
