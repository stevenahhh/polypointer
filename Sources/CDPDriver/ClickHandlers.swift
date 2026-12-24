import Foundation
import SeatCore

extension PageSession {
    private static let clickEvents: Set<String> = [
        "click", "mousedown", "mouseup", "pointerdown", "pointerup", "touchstart", "touchend",
    ]
    private static let maxDepth = 100

    /// Where the page has scripts that hear a click on the element. Anything that could not be asked
    /// makes the answer unknown.
    func clickHandlers(
        of token: String, in document: PageDocument, until deadline: Moment
    ) async -> ElementSignals.ClickHandlers {
        let group = "path-\(UUID().uuidString)"
        defer { _ = send("Runtime.releaseObjectGroup", ["objectGroup": .string(group)]) }
        do {
            let count = try await read("pathLength", [.string(token)], in: document, until: deadline).int ?? 0
            guard (1...Self.maxDepth).contains(count) else { return .unknown }
            let nodes = (0..<count).map { index in
                send("Runtime.callFunctionOn", Self.invocation(
                    "pathNode", [.string(token), .number(Double(index))], document, byValue: false, group: group
                ))
            }
            // Asked in the world of the page: for a window, the browser lists the listeners of one world only.
            let window = send("Runtime.evaluate", ["expression": "window", "objectGroup": .string(group)])
            var questions: [CDPCall] = []
            for (index, node) in (nodes + [window]).enumerated() {
                let answer = try await connection.answer(to: node, until: deadline)
                guard let handle = answer["result"]?["objectId"] else { return .unknown }
                // A click can also land on something inside the element. For nodes, `pierce` includes every world.
                questions.append(send("DOMDebugger.getEventListeners", [
                    "objectId": handle, "depth": index == 0 ? -1 : 1, "pierce": true,
                ]))
            }
            var hears: [Bool] = []
            for question in questions {
                guard let listeners = try await connection.answer(to: question, until: deadline)["listeners"]?.array else {
                    return .unknown
                }
                hears.append(listeners.contains { Self.clickEvents.contains($0["type"]?.string ?? "") })
            }
            return hears[0] ? .onElement : hears.contains(true) ? .onAncestor : .none
        } catch {
            return .unknown
        }
    }
}
