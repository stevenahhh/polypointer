import Foundation
import SeatCore

extension PageSession {
    /// What makes an element inside another one a control of its own.
    static let clickEvents: Set<String> = [
        "click", "mousedown", "mouseup", "pointerdown", "pointerup", "touchstart", "touchend",
    ]
    private static let maxDepth = 100

    /// Where the page has scripts that hear a click on the element. Anything that could not be asked
    /// makes the answer unknown.
    func clickHandlers(
        of token: String, in document: PageDocument, until deadline: Moment
    ) async -> ElementSignals.ClickHandlers {
        do {
            let count = try await read("pathLength", [.string(token)], in: document, until: deadline).int ?? 0
            guard (1...Self.maxDepth).contains(count) else { return .unknown }
            let events = try await read("events", [.string(token)], in: document, until: deadline).array ?? []
            guard !events.isEmpty else { return .unknown }
            let hears = try await listeners(
                "pathNode", token, count: count, to: Set(events.compactMap(\.string)), withWindow: true, in: document, until: deadline
            )
            guard let hears else { return .unknown }
            return hears[0] ? .onElement : hears.contains(true) ? .onAncestor : .none
        } catch {
            return .unknown
        }
    }

    /// For each of the nodes that `method` of the reader returns for 0..<count, whether a script hears one
    /// of `events` there. With the window, the first node counts with everything inside it, where a click
    /// can also land, and the window comes last. Nil when a node could not be asked.
    func listeners(
        _ method: String, _ token: String, count: Int, to events: Set<String>, withWindow: Bool, in document: PageDocument,
        until deadline: Moment
    ) async throws(CDPFailure) -> [Bool]? {
        let group = "path-\(UUID().uuidString)"
        defer { _ = send("Runtime.releaseObjectGroup", ["objectGroup": .string(group)]) }
        var nodes = (0..<count).map { index in
            send("Runtime.callFunctionOn", Self.invocation(
                method, [.string(token), .number(Double(index))], document, byValue: false, group: group
            ))
        }
        if withWindow {
            // Asked in the world of the page: for a window, the browser lists the listeners of one world only.
            nodes.append(send("Runtime.evaluate", ["expression": "window", "objectGroup": .string(group)]))
        }
        var questions: [CDPCall] = []
        for (index, node) in nodes.enumerated() {
            guard let handle = try await connection.answer(to: node, until: deadline)["result"]?["objectId"] else { return nil }
            // For nodes, `pierce` includes every world.
            questions.append(send("DOMDebugger.getEventListeners", [
                "objectId": handle, "depth": withWindow && index == 0 ? -1 : 1, "pierce": true,
            ]))
        }
        var hears: [Bool] = []
        for question in questions {
            guard let found = try await connection.answer(to: question, until: deadline)["listeners"]?.array else { return nil }
            hears.append(found.contains { events.contains($0["type"]?.string ?? "") })
        }
        return hears
    }
}
