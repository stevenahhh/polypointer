import SeatCore

/// Where a pointer event meets its target.
struct Aim: Hashable, Sendable {
    let token: String
    /// What a press here sets off. A classifier is told about this and nothing else.
    let judged: String
    let x: Double
    let y: Double
    /// The same point in whole pixels of the document, and the browser's number of the node there. Nil
    /// for a frame, into which only the browser looks.
    let column: Int
    let row: Int
    let node: Int?
    /// The browser's identifier of the frame there, if a frame gets the event.
    let frame: String?
    let isDraggable: Bool
    let isSecure: Bool
    /// How the expected condition stood at the last look, and what was around the judged element.
    var condition: String?
    var around: Around?
}

enum Pointing: Sendable {
    case met(Aim)
    case offscreen
    /// A press there would set off another element, or more than one: these.
    case other([JSONValue])
    /// The target changed, or something is there that the reader cannot see, as in a closed shadow root.
    case unknown
    /// The point belongs to a frame, and frames of its kind were not measured.
    case frame
}

enum PointerUse: String, Sendable {
    case press, drop, wheel
}

extension BrowserVerdicts {
    func allows(frame: String) -> Bool {
        switch frame {
        case "none": true
        case "sameSite": sameSiteFrame == .go
        default: crossOriginFrame == .go
        }
    }
}

/// Decides what a point hits, for signals, for the first look and for the last one before a press. The
/// reader names the element, and the browser, which also sees what is hidden from scripts, must agree.
extension PageSession {
    private static let maxInnerNodes = 20

    func point(
        at spec: [String: JSONValue], for use: PointerUse, _ verdicts: BrowserVerdicts, in document: PageDocument,
        until deadline: Moment
    ) async throws(CDPFailure) -> Pointing {
        let found = try await read("aim", [.object(spec), .string(use.rawValue)], in: document, until: deadline)
        if let problem = found["problem"] { return Self.pointing(problem, found) }
        guard let token = found["token"]?.string, let judged = found["judged"]?.string, let frame = found["frame"]?.string,
              let x = found["x"]?.number, let y = found["y"]?.number, let column = found["column"]?.int, let row = found["row"]?.int
        else { return .unknown }
        guard verdicts.allows(frame: frame) else { return .frame }
        var node: Int?, frameID: String?
        if frame == "none" {
            let seen = send("DOM.getNodeForLocation", ["x": .number(Double(column)), "y": .number(Double(row))])
            guard let handle = try await handle("aimedNode", in: document, until: deadline) else { return .unknown }
            node = try await describe(handle, until: deadline)["backendNodeId"]?.int
            guard let node, try await nodeNumber(seen, until: deadline) == node else { return .unknown }
        } else if let handle = try await handle("aimedNode", in: document, until: deadline) {
            frameID = try await describe(handle, until: deadline)["frameId"]?.string
        }
        if let inner = found["inner"]?.int, inner > 0 {
            if let other = try await listeningNode(before: judged, count: inner, in: document, until: deadline) { return other }
        }
        return .met(Aim(
            token: token, judged: judged, x: x, y: y, column: column, row: row, node: node, frame: frameID,
            isDraggable: found["draggable"]?.bool ?? false, isSecure: found["secure"]?.bool ?? true
        ))
    }

    /// The last look before the event that matters. What is under the pointer may have been drawn anew,
    /// as long as the same target gets the event; then everything about the point is asked again.
    func confirm(
        _ aim: Aim, for use: PointerUse, _ verdicts: BrowserVerdicts, in document: PageDocument, until deadline: Moment
    ) async throws(CDPFailure) -> Pointing {
        var aim = aim
        for _ in 0..<3 {
            let seen = aim.node.map { _ in
                send("DOM.getNodeForLocation", ["x": .number(Double(aim.column)), "y": .number(Double(aim.row))])
            }
            let now = try await read(
                "confirm", [.string(aim.token), .number(aim.x), .number(aim.y), .string(use.rawValue), .string(aim.judged)],
                in: document, until: deadline
            )
            if let problem = now["problem"] { return Self.pointing(problem, now) }
            guard let frame = now["frame"]?.string else { return .unknown }
            guard verdicts.allows(frame: frame) else { return .frame }
            var node: Int?
            if let seen { node = try await nodeNumber(seen, until: deadline) }
            if now["moved"]?.bool == false, node == aim.node {
                aim.condition = now["condition"]?.string
                aim.around = Around(now["around"])
                return .met(aim)
            }
            let again = try await point(
                at: ["token": .string(aim.token), "x": .number(aim.x), "y": .number(aim.y)], for: use, verdicts, in: document,
                until: deadline
            )
            guard case .met(let next) = again else { return again }
            aim = next
        }
        return .unknown
    }

    private static func pointing(_ problem: JSONValue, _ answer: JSONValue) -> Pointing {
        switch problem.string {
        case "offscreen": return .offscreen
        case "other":
            let others = answer["others"]?.array ?? []
            return others.isEmpty ? .unknown : .other(others)
        default: return .unknown
        }
    }

    /// Nil when the browser finds nothing there.
    private func nodeNumber(_ question: CDPCall, until deadline: Moment) async throws(CDPFailure) -> Int? {
        do {
            return try await connection.answer(to: question, until: deadline)["backendNodeId"]?.int
        } catch .failed {
            return nil
        }
    }

    /// An element between the pointer and the target that has a script for clicks is a control of its
    /// own, whatever it looks like.
    private func listeningNode(
        before token: String, count: Int, in document: PageDocument, until deadline: Moment
    ) async throws(CDPFailure) -> Pointing? {
        guard count <= Self.maxInnerNodes else { return .unknown }
        let hears = try await listeners(
            "innerNode", token, count: count, to: Self.clickEvents, deep: 0, withWindow: false, in: document, until: deadline
        )
        guard let hears else { return .unknown }
        guard let index = hears.firstIndex(of: true) else { return nil }
        let other = try await read("innerRecord", [.string(token), .number(Double(index))], in: document, until: deadline)
        return .other([other])
    }

    // MARK: Focus

    /// The focused element. `isKnown` is false when it hides what is focused inside it, or when a key could
    /// set off another control around it.
    func focus(in document: PageDocument, until deadline: Moment) async throws(CDPFailure) -> (token: String?, isKnown: Bool) {
        let focused = try await read("focused", in: document, until: deadline)
        guard let token = focused["token"]?.string else { return (nil, true) }
        guard focused["isClear"]?.bool == true else { return (token, false) }
        guard let handle = try await handle("activeNode", in: document, until: deadline) else { return (token, false) }
        let roots = try await describe(handle, until: deadline)["shadowRoots"]?.array ?? []
        return (token, !roots.contains { $0["shadowRootType"] == "closed" })
    }
}
