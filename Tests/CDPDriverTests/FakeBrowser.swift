import CoreGraphics
import Foundation
import SeatCore
import Synchronization
@testable import CDPDriver

/// A browser that speaks the protocol from a script. The shapes of its answers, errors and events
/// were recorded from Chrome 156, reduced to the fields a client can use.
final class FakeBrowser: CDPSocketOpening {
    struct Page: Sendable {
        var target = "PAGE-1"
        var type = "page"
        var title = "Board"
        var url = "https://example.test/board"
        var window = 1
        var bounds = Fixture.frame
        var loader = "LOADER-1"
    }

    struct Command: Sendable, Equatable {
        let method: String
        let params: JSONValue
        let session: String?
        let connection: Int

        /// Such as "mousePressed" or "drop"; the method itself for commands without a type.
        var name: String { params["type"]?.string ?? method }
    }

    enum Reaction: Sendable {
        case result(JSONValue)
        case error(Int, String)
        case silence
        /// The connection ends without an answer.
        case drop
    }

    private struct State {
        var pages: [Page] = [Page()]
        var commands: [Command] = []
        var connections: [Int: @Sendable (CDPSocketEvent) -> Void] = [:]
        var opened = 0
        var sessions: [String: String] = [:]
        var readers: [String: String] = [:]
        var refusesConnections = false
        var override: @Sendable (Command) -> Reaction? = { _ in nil }
        var reader: @Sendable (String, JSONValue) -> Reaction? = { _, _ in nil }
        var after: @Sendable (Command) -> Void = { _ in }
        var refused = Signal()
        var dragData: JSONValue = ["items": [["mimeType": "text/plain", "data": "payload"]], "dragOperationsMask": -1]
    }

    private let state = Mutex(State())

    // MARK: Script

    func setPages(_ pages: [Page]) { state.withLock { $0.pages = pages } }

    func changePage(_ change: (inout Page) -> Void) { state.withLock { change(&$0.pages[0]) } }

    /// Answers a command in another way; nil keeps the normal answer.
    func on(_ override: @escaping @Sendable (Command) -> Reaction?) { state.withLock { $0.override = override } }

    /// Answers a method of the page reader in another way.
    func onRead(_ reader: @escaping @Sendable (String, JSONValue) -> Reaction?) { state.withLock { $0.reader = reader } }

    /// Runs after a command arrived and before it is answered.
    func after(_ action: @escaping @Sendable (Command) -> Void) { state.withLock { $0.after = action } }

    func setDragData(_ data: JSONValue) { state.withLock { $0.dragData = data } }

    func refuseConnections(_ refuses: Bool = true) { state.withLock { $0.refusesConnections = refuses } }

    /// Fires when a connection was refused.
    var refused: Signal { state.withLock { $0.refused } }

    var commands: [Command] { state.withLock { $0.commands } }

    /// The names of everything that reaches the page as input, or changes how input works.
    var input: [String] {
        commands.filter { $0.method.hasPrefix("Input.") && !$0.isProbe || ["DOM.focus", "DOM.scrollIntoViewIfNeeded"].contains($0.method) }.map(\.name)
    }

    func dropConnection(_ number: Int) {
        state.withLock { $0.connections.removeValue(forKey: number) }?(.closed)
    }

    /// Sends an event of a session, for example a crash of the page.
    func emit(_ method: String, toSessionsOf target: String) {
        let sessions = state.withLock { state in state.sessions.filter { $0.value == target }.map(\.key) }
        for session in sessions { emit(["method": .string(method), "params": [:], "sessionId": .string(session)], session) }
    }

    func emit(_ message: JSONValue, _ session: String) {
        guard let number = Int(session.split(separator: "/")[0]) else { return }
        deliver(message, to: number)
    }

    private func deliver(_ message: JSONValue, to number: Int) {
        let receive = state.withLock { $0.connections[number] }
        receive?(.message(message.encoded!))
    }

    // MARK: Connection

    private final class Socket: CDPSocket {
        let number: Int
        let browser: FakeBrowser
        private let queue: AsyncStream<Data>.Continuation

        init(number: Int, browser: FakeBrowser) {
            self.number = number
            self.browser = browser
            let (messages, queue) = AsyncStream.makeStream(of: Data.self)
            self.queue = queue
            // As in the real one, sending returns before anything is handled, in order.
            Task.detached { for await message in messages { browser.handle(message, from: number) } }
        }

        func send(_ message: Data) { queue.yield(message) }

        func close() {
            queue.finish()
            browser.dropConnection(number)
        }
    }

    func open(
        _ endpoint: BrowserEndpoint, pid: Int32, until deadline: Moment,
        receive: @escaping @Sendable (CDPSocketEvent) -> Void
    ) async throws(CDPFailure) -> any CDPSocket {
        let number: Int? = state.withLock { state in
            guard !state.refusesConnections else { return nil }
            state.opened += 1
            state.connections[state.opened] = receive
            return state.opened
        }
        guard let number else {
            refused.fire()
            throw .notSent
        }
        return Socket(number: number, browser: self)
    }

    private func handle(_ data: Data, from number: Int) {
        guard let message = JSONValue(parsing: data), let id = message["id"], let method = message["method"]?.string else { return }
        let command = Command(
            method: method, params: message["params"] ?? [:], session: message["sessionId"]?.string, connection: number
        )
        let (override, after) = state.withLock { state in
            state.commands.append(command)
            return (state.override, state.after)
        }
        after(command)
        var answer: [String: JSONValue] = ["id": id]
        if let session = command.session { answer["sessionId"] = .string(session) }
        switch override(command) ?? normal(command) {
        case .result(let result): answer["result"] = result
        case .error(let code, let text): answer["error"] = ["code": .number(Double(code)), "message": .string(text)]
        case .silence: return
        case .drop: return dropConnection(number)
        }
        deliver(.object(answer), to: number)
    }

    private func normal(_ command: Command) -> Reaction {
        if command.isProbe { return .error(-32602, "Invalid parameters") }
        let pages = state.withLock { $0.pages }
        if command.session == nil { return browserAnswer(command, pages) }
        guard let page = state.withLock({ state in
            command.session.flatMap { state.sessions[$0] }.flatMap { target in state.pages.first { $0.target == target } }
        }) else { return .error(-32001, "Session with given id not found.") }

        switch command.method {
        case "Browser.getWindowForTarget":
            return .result(["windowId": .number(Double(page.window)), "bounds": [
                "left": .number(page.bounds.minX), "top": .number(page.bounds.minY),
                "width": .number(page.bounds.width), "height": .number(page.bounds.height), "windowState": "normal",
            ]])
        case "Page.getFrameTree":
            return .result(["frameTree": ["frame": ["id": .string(page.target), "loaderId": .string(page.loader), "url": .string(page.url)]]])
        case "Page.createIsolatedWorld": return .result(["executionContextId": 6])
        case "Page.getLayoutMetrics":
            return .result(["cssVisualViewport": ["clientWidth": 800, "clientHeight": 600, "scale": 1, "zoom": 1]])
        case "Runtime.evaluate" where command.params["expression"] == "window":
            return .result(["result": ["type": "object", "objectId": "window"]])
        case "Runtime.evaluate":
            let object = "reader-\(command.connection)-\(page.loader)"
            let nonce = command.params["expression"]?.string?.suffix(38).prefix(36) ?? ""
            state.withLock { $0.readers[object] = String(nonce) }
            return .result(["result": ["type": "object", "objectId": .string(object)]])
        case "Runtime.callFunctionOn":
            return read(command, page)
        case "Input.dispatchMouseEvent":
            if command.name == "mouseMoved", command.params["buttons"]?.int == 1, let session = command.session {
                let data = state.withLock { $0.dragData }
                emit(["method": "Input.dragIntercepted", "params": ["data": data], "sessionId": .string(session)], session)
            }
            return .result([:])
        case "DOM.getNodeForLocation": return .result(["backendNodeId": 7])
        // The nodes on the path of a press, "node-0" and so on, have the numbers from 100.
        case "DOM.describeNode":
            let onPath = command.params["objectId"]?.string.flatMap { $0.hasPrefix("node-") ? Int($0.dropFirst(5)) : nil }
            return .result(["node": ["backendNodeId": .number(Double(onPath.map { $0 + 100 } ?? 7))]])
        case "DOM.resolveNode":
            let number = command.params["backendNodeId"]?.int ?? 7
            return .result(["object": ["objectId": .string(number < 100 ? "secret-\(number)" : "node-\(number - 100)")]])
        case "DOMDebugger.getEventListeners":
            return .result(["listeners": [["type": "drop"]]])
        default:
            return .result([:])
        }
    }

    private func browserAnswer(_ command: Command, _ pages: [Page]) -> Reaction {
        switch command.method {
        case "Browser.getVersion": return .result(["product": "Chrome/156.0.8078.47", "protocolVersion": "1.3"])
        case "Target.getTargets":
            return .result(["targetInfos": .array(pages.map { page in
                ["targetId": .string(page.target), "type": .string(page.type), "title": .string(page.title), "url": .string(page.url)]
            })])
        case "Target.attachToTarget":
            guard let target = command.params["targetId"]?.string, pages.contains(where: { $0.target == target }) else {
                return .error(-32602, "No target with given id found")
            }
            let session = state.withLock { state in
                let session = "\(command.connection)/\(state.sessions.count + 1)"
                state.sessions[session] = target
                return session
            }
            return .result(["sessionId": .string(session)])
        // Chrome 156 stops answering for good when it is asked like this about a page that is gone.
        case "Browser.getWindowForTarget": return .silence
        default: return .result([:])
        }
    }

    private func read(_ command: Command, _ page: Page) -> Reaction {
        let object = command.params["objectId"]?.string ?? ""
        guard object.hasSuffix(page.loader), let nonce = state.withLock({ $0.readers[object] }),
              let arguments = command.params["arguments"]?.array, let name = arguments[0]["value"]?.string
        else { return .error(-32000, "Cannot find context with specified id") }
        let given = arguments[1]["value"] ?? []
        if let scripted = state.withLock({ $0.reader })(name, given) {
            guard case .result(let value) = scripted else { return scripted }
            return .result(["result": ["value": value]])
        }
        if ["element", "untoldNode", "aimedNode", "innerNode"].contains(name) { return .result(["result": ["type": "object", "objectId": "element-1"]]) }
        if name == "hostNode" { return .result(["result": ["type": "object", "objectId": "host"]]) }
        if name == "pathNode" { return .result(["result": ["type": "object", "objectId": .string("node-\(given.array?[1].int ?? 9)")]]) }
        return .result(["result": ["value": Self.readerAnswer(name, given, nonce)]])
    }

    /// What the reader answers when it aims at `token`.
    static func aim(_ token: String, frame: String = "none", inner: Int = 0, also: [JSONValue] = []) -> JSONValue {
        ["token": .string(token), "judged": .string(token), "x": 1, "y": 1, "column": 1, "row": 1, "frame": .string(frame),
         "draggable": true, "secure": false, "hosts": 1, "also": .array(also), "inner": .number(Double(inner))]
    }

    /// A page with one element, "card", on which every action works.
    private static func readerAnswer(_ name: String, _ arguments: JSONValue, _ nonce: String) -> JSONValue {
        let token = JSONValue.string(nonce + "-1"), around: JSONValue = ["inItem": "no", "texts": [], "inDialogOrBar": "no"]
        switch name {
        case "size": return ["width": 800, "height": 600]
        case "observe":
            return ["truncated": false, "elements": [[
                "token": token, "role": "button", "label": "card", "value": .null, "secure": false,
                "x": 10, "y": 20, "width": 100, "height": 30,
            ]]]
        case "signals":
            return ["token": token, "role": "button", "origin": "native", "label": "card", "text": "card", "secure": false,
                    "isDefault": false, "submits": false, "form": .null, "around": around]
        case "aim":
            let spec = arguments.array?.first
            return ["token": token, "judged": token, "x": spec?["x"] ?? 60, "y": spec?["y"] ?? 35, "column": 60, "row": 35, "frame": "none",
                    "draggable": true, "secure": false, "hosts": 1, "also": [], "inner": 0]
        case "confirm": return ["frame": "none", "moved": false, "also": [], "around": around]
        case "around": return around
        case "focused": return ["token": token, "isClear": true, "hosts": 1]
        case "proof", "untilProof":
            return ["by": "element", "arrived": true, "elsewhere": false, "condition": .null, "before": .null]
        case "textArrived", "untilText", "scrolled", "untilScrolled": return true
        case "untilHolds": return "holds"
        case "path": return ["count": 2, "own": 1, "deep": 1, "events": ["click", "focus"]]
        case "untold", "hosts": return 0
        case "others": return []
        default: return [:]
        }
    }
}

extension FakeBrowser.Command {
    /// A command sent without its parameters, only to see whether the browser knows it.
    var isProbe: Bool { method.hasPrefix("Input.") && params == [:] }
}

struct FakeLauncher: BrowserLaunching {
    let start: @Sendable ([String]) async throws -> Int32

    func launch(arguments: [String]) async throws -> Int32 { try await start(arguments) }
}
