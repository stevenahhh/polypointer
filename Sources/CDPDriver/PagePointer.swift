import SeatCore

/// Where a pointer event meets its target.
struct Aim: Hashable, Sendable {
    let token: String
    /// What a press here sets off. A classifier is told about this and nothing else.
    let judged: String
    let x: Double
    let y: Double
    /// What only the browser can tell: a closed shadow root lies in the target or around it, and something can wait in
    /// there, or something is drawn over its words.
    let doubt: ElementSignals.Unproven?
    /// The browser's identifier of the frame there, if a frame gets the event.
    let frame: String?
    let isDraggable: Bool
    let isSecure: Bool
    /// How the expected condition stood at the last look, and what was around the judged element.
    var condition: String?
    var around = Around(nil)
    var texts = TextsLook.notCompared
}

enum Pointing: Sendable {
    case met(Aim)
    case offscreen
    /// The pointer would reach this other element.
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

/// Finds out what a point hits. The reader sees it by the browser's own hit test.
extension PageSession {
    private static let maxHosts = 1000

    func point(
        at spec: [String: JSONValue], for use: PointerUse, _ verdicts: BrowserVerdicts, in document: PageDocument,
        until deadline: Moment
    ) async throws(CDPFailure) -> Pointing {
        let found = try await read("aim", [.object(spec), .string(use.rawValue)], in: document, until: deadline)
        if let problem = found["problem"] { return Self.pointing(problem, found) }
        guard let token = found["token"]?.string, let judged = found["judged"]?.string, let frame = found["frame"]?.string,
              let x = found["x"]?.number, let y = found["y"]?.number
        else { return .unknown }
        guard verdicts.allows(frame: frame) else { return .frame }
        var doubt = try await doubt(about: found["hosts"], in: document, until: deadline)
        if doubt == nil, found["isProven"]?.bool == true,
           try await isDrawnOver(judged, found["column"], found["row"], in: document, until: deadline) {
            doubt = .notReadable
        }
        var frameID: String?
        if frame != "none", let handle = try await handle("aimedNode", in: document, until: deadline) {
            frameID = try await describe(handle, until: deadline)["frameId"]?.string
        }
        return .met(Aim(
            token: token, judged: judged, x: x, y: y, doubt: doubt, frame: frameID,
            isDraggable: found["draggable"]?.bool ?? false, isSecure: found["secure"]?.bool ?? true
        ))
    }

    /// The last look before an event, in one single answer, so that a page cannot be right about each part at
    /// another moment. `judged` is the element that a rating knows, if one does.
    func confirm(
        _ aim: Aim, for use: PointerUse, judged: String?, _ verdicts: BrowserVerdicts, in document: PageDocument, until deadline: Moment
    ) async throws(CDPFailure) -> Pointing {
        let now = try await read("confirm", [
            .string(aim.token), .number(aim.x), .number(aim.y), .string(use.rawValue), judged.map { .string($0) } ?? .null,
        ], in: document, until: deadline)
        if let problem = now["problem"] { return Self.pointing(problem, now) }
        guard let frame = now["frame"]?.string, now["same"]?.bool == true else { return .unknown }
        guard verdicts.allows(frame: frame) else { return .frame }
        var aim = aim
        aim.condition = now["condition"]?.string
        aim.around = Around(now)
        return .met(aim)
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

    /// Whether one of the possible hosts that the reader listed last has a closed shadow root. Also true when
    /// there are too many to ask or one of them cannot be asked.
    func hasClosedRoot(_ count: JSONValue?, in document: PageDocument, until deadline: Moment) async throws(CDPFailure) -> Bool {
        guard let count = count?.int, count <= Self.maxHosts else { return true }
        let handles = (0..<count).map { index in
            send("Runtime.callFunctionOn", Self.invocation("hostNode", [.number(Double(index))], document, byValue: false))
        }
        var questions: [CDPCall] = []
        for handle in handles {
            guard let object = try await connection.answer(to: handle, until: deadline)["result"]?["objectId"] else { return true }
            questions.append(send("DOM.describeNode", ["objectId": object]))
        }
        for question in questions {
            guard let node = try await connection.answer(to: question, until: deadline)["node"] else { return true }
            if node["shadowRoots"]?.array?.contains(where: { $0["shadowRootType"] == "closed" }) == true { return true }
        }
        return false
    }

    func doubt(
        about hosts: JSONValue?, in document: PageDocument, until deadline: Moment
    ) async throws(CDPFailure) -> ElementSignals.Unproven? {
        try await hasClosedRoot(hosts, in: document, until: deadline) ? .otherParts : nil
    }

    /// Whether something else lies over the words of a control, also where it takes no clicks: a person reads that.
    /// The browser wants the place in the document. Only for a control that is proven, so it holds no field.
    private func isDrawnOver(
        _ token: String, _ column: JSONValue?, _ row: JSONValue?, in document: PageDocument, until deadline: Moment
    ) async throws(CDPFailure) -> Bool {
        guard let x = column?.number, let y = row?.number, let handle = try await handle("element", [.string(token)], in: document, until: deadline)
        else { return true }
        let hit = try await call("DOM.getNodeForLocation", [
            "x": .number(x.rounded()), "y": .number(y.rounded()), "ignorePointerEventsNone": true,
        ], until: deadline)["backendNodeId"]?.int
        let control = try await call("DOM.describeNode", ["objectId": .string(handle), "depth": -1], until: deadline)["node"] ?? .null
        return hit.map { !Self.numbers(in: control).contains($0) } ?? true
    }

    /// The numbers of a node and of everything in it, the parts that a style draws included.
    private static func numbers(in node: JSONValue) -> Set<Int> {
        let parts = ["children", "pseudoElements"].flatMap { node[$0]?.array ?? [] }
        return parts.reduce(Set([node["backendNodeId"]?.int].compactMap(\.self))) { $0.union(numbers(in: $1)) }
    }

    // MARK: Focus

    func focus(in document: PageDocument, until deadline: Moment) async throws(CDPFailure) -> (token: String?, doubt: ElementSignals.Unproven?) {
        let focused = try await read("focused", in: document, until: deadline)
        guard let token = focused["token"]?.string else { return (nil, nil) }
        return (token, try await doubt(about: focused["hosts"], in: document, until: deadline))
    }
}
