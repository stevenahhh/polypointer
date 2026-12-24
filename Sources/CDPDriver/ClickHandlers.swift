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
            let path = try await read("path", [.string(token)], in: document, until: deadline)
            guard let count = path["count"]?.int, (1...Self.maxDepth).contains(count), let own = path["own"]?.int, let deep = path["deep"]?.int,
                  let events = path["events"]?.array, !events.isEmpty
            else { return .unknown }
            let hears = try await listeners(
                "pathNode", token, count: count, to: Set(events.compactMap(\.string)), deep: deep, withWindow: true, in: document, until: deadline
            )
            guard let hears else { return .unknown }
            return hears.prefix(own).contains(true) ? .onElement : hears.contains(true) ? .onAncestor : .none
        } catch {
            return .unknown
        }
    }

    /// For each of the nodes that `method` of the reader returns for 0..<count, whether a script hears one
    /// of `events` there. The first `deep` nodes count with everything inside them, where a click can also
    /// land. The window comes last, if it is asked. Nil when a node could not be asked.
    func listeners(
        _ method: String, _ token: String, count: Int, to events: Set<String>, deep: Int, withWindow: Bool, in document: PageDocument,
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
            nodes.append(send("Runtime.evaluate", ["expression": "window", "objectGroup": .string(group)]))
        }
        // The browser lists the listeners of the world that a handle belongs to. Asking for all worlds with
        // `pierce` is no way out: it can crash the page (Chrome 156, seen with nested controls).
        var descriptions: [CDPCall] = [], window: JSONValue?
        for (index, node) in nodes.enumerated() {
            guard let handle = try await connection.answer(to: node, until: deadline)["result"]?["objectId"] else { return nil }
            if index == count { window = handle } else { descriptions.append(send("DOM.describeNode", ["objectId": handle])) }
        }
        var resolutions: [CDPCall] = []
        for description in descriptions {
            guard let number = try await connection.answer(to: description, until: deadline)["node"]?["backendNodeId"] else { return nil }
            resolutions.append(send("DOM.resolveNode", ["backendNodeId": number, "objectGroup": .string(group)]))
        }
        var handles: [JSONValue] = []
        for resolution in resolutions {
            guard let handle = try await connection.answer(to: resolution, until: deadline)["object"]?["objectId"] else { return nil }
            handles.append(handle)
        }
        let questions = (handles + [window].compactMap { $0 }).enumerated().map { index, handle in
            send("DOMDebugger.getEventListeners", ["objectId": handle, "depth": index < deep ? -1 : 1])
        }
        var hears: [Bool] = []
        for question in questions {
            guard let found = try await connection.answer(to: question, until: deadline)["listeners"]?.array else { return nil }
            hears.append(found.contains { events.contains($0["type"]?.string ?? "") })
        }
        return hears
    }
}
