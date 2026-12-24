import CoreGraphics
import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import SystemKit
@testable import CDPDriver
@testable import PolypointerApp

/// The page in the first window of the desk: an item with five texts and a button "Delete". It answers the protocol
/// and the reader in the shapes that the tests of the driver recorded; how a page is read is tested there.
final class FakeWebPage: CDPSocketOpening {
    private struct State {
        var name = "Alice"
        var hasPressed = false
        var nonce = ""
    }

    private let state = Mutex(State())

    var hasPressed: Bool { state.withLock { $0.hasPressed } }
    func rename(_ name: String) { state.withLock { $0.name = name } }

    func drivers(_ services: SystemServices, _ clock: any EngineClock) -> Drivers {
        let host = BrowserHost(
            profile: BrowserProfile(directory: URL(filePath: "/nonexistent/polypointer-tests"))!,
            verdicts: BrowserVerdicts(launch: .go, coveredDrag: .go), launcher: nil, opener: self, clock: clock
        )
        let endpoint = BrowserEndpoint(activePortFile: Data("9222\n/devtools/browser/0a1b2c3d-0000-4000-8000-0123456789ab".utf8))!
        // No process has the number of this window, so there is none to watch.
        host.keep(BrowserLink(pid: Desk.first.pid, endpoint: endpoint, isPersons: false, opener: self, clock: clock))
        let driver = BrowserDriver(host: host, catalog: services.catalog)
        return Drivers(backends: [driver], readers: [BrowserReader(driver: driver)])
    }

    private final class Socket: CDPSocket {
        private let queue: AsyncStream<Data>.Continuation

        init(_ page: FakeWebPage, _ receive: @escaping @Sendable (CDPSocketEvent) -> Void) {
            let (messages, queue) = AsyncStream.makeStream(of: Data.self)
            self.queue = queue
            Task.detached {
                for await message in messages { if let answer = page.answer(message) { receive(.message(answer)) } }
                receive(.closed)
            }
        }

        func send(_ message: Data) { queue.yield(message) }
        func close() { queue.finish() }
    }

    func open(
        _ endpoint: BrowserEndpoint, pid: Int32, until deadline: Moment, receive: @escaping @Sendable (CDPSocketEvent) -> Void
    ) async throws(CDPFailure) -> any CDPSocket { Socket(self, receive) }

    private func answer(_ message: Data) -> Data? {
        guard let command = JSONValue(parsing: message), let id = command["id"], let method = command["method"]?.string else { return nil }
        let params = command["params"] ?? [:]
        var answer: [String: JSONValue] = ["id": id]
        if let session = command["sessionId"] { answer["sessionId"] = session }
        if method.hasPrefix("Input."), params == [:] {
            answer["error"] = ["code": -32602, "message": "Invalid parameters"]
        } else {
            answer["result"] = result(method, params)
        }
        return JSONValue.object(answer).encoded
    }

    private func result(_ method: String, _ params: JSONValue) -> JSONValue {
        let area = Desk.frame(1)
        switch method {
        case "Target.getTargets":
            return ["targetInfos": [["targetId": "PAGE", "type": "page", "title": "A", "url": "https://example.test/"]]]
        case "Target.attachToTarget": return ["sessionId": "S"]
        case "Browser.getWindowForTarget":
            return ["windowId": 1, "bounds": [
                "left": .number(area.minX), "top": .number(area.minY), "width": .number(area.width), "height": .number(area.height),
                "windowState": "normal",
            ]]
        case "Page.getFrameTree": return ["frameTree": ["frame": ["id": "PAGE", "loaderId": "L", "url": "https://example.test/"]]]
        case "Page.createIsolatedWorld": return ["executionContextId": 6]
        case "Page.getLayoutMetrics": return ["cssVisualViewport": ["clientWidth": 400, "clientHeight": 300, "scale": 1, "zoom": 1]]
        case "Runtime.evaluate":
            // The reader is made with the nonce as its last argument.
            state.withLock { $0.nonce = String(params["expression"]?.string?.suffix(38).prefix(36) ?? "") }
            return ["result": ["type": "object", "objectId": "reader"]]
        case "Runtime.callFunctionOn":
            let name = params["arguments"]?.array?.first?["value"]?.string ?? ""
            if ["element", "hostNode"].contains(name) { return ["result": ["type": "object", "objectId": "node"]] }
            return ["result": ["value": read(name)]]
        case "DOM.describeNode": return ["node": ["backendNodeId": 7]]
        case "Input.dispatchMouseEvent":
            if params["type"] == "mousePressed" { state.withLock { $0.hasPressed = true } }
            return [:]
        default: return [:]
        }
    }

    private func read(_ name: String) -> JSONValue {
        let (person, nonce) = state.withLock { ($0.name, $0.nonce) }
        let token = JSONValue.string(nonce + "-1"), texts: JSONValue = ["4", "3", "2", .string(person), "1"]
        switch name {
        case "size": return ["width": 400, "height": 300]
        case "observe":
            return ["truncated": false, "elements": [[
                "token": token, "role": "button", "label": "Delete", "value": .null, "secure": false, "x": 10, "y": 20, "width": 100, "height": 30,
            ]]]
        case "signals":
            return ["token": token, "role": "button", "origin": "native", "label": "Delete", "text": "Delete", "secure": false,
                    "isDefault": false, "submits": false, "form": .null, "unproven": .null, "inDialogOrBar": "no", "inItem": "yes",
                    "texts": texts, "beside": 0, "words": .null, "wasSecret": false]
        case "aim": return ["token": token, "judged": token, "x": 60, "y": 35, "frame": "none", "draggable": false, "secure": false, "hosts": 1]
        case "around": return ["inItem": "yes", "texts": texts]
        case "confirm": return ["frame": "none", "same": true, "inItem": "yes", "texts": texts]
        case "proof", "untilProof": return ["by": "element", "arrived": true, "elsewhere": false, "condition": .null, "before": .null]
        case "holds": return true
        case "isField": return false
        case "untold": return 0
        case "hosts": return 1
        default: return [:]
        }
    }
}
