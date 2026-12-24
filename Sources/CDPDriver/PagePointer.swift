import SeatCore

/// Where a pointer event meets its target.
struct Aim: Hashable, Sendable {
    let token: String
    /// What a press here sets off. A classifier is told about this and nothing else.
    let judged: String
    /// The other controls that the same press sets off.
    let also: [String]
    let x: Double
    let y: Double
    /// The same point in whole pixels of the document, and the browser's number of the node there. Nil
    /// for a frame, into which only the browser looks.
    let column: Int
    let row: Int
    let node: Int?
    /// Handles of the elements on the way of the press that could have a closed shadow root.
    let hosts: [String]
    /// The browser's identifier of the frame there, if a frame gets the event.
    let frame: String?
    let isDraggable: Bool
    let isSecure: Bool
    /// How the expected condition stood at the last look, and what was around the judged element and the others.
    var condition: String?
    var around: [Around] = []
}

enum Pointing: Sendable {
    case met(Aim)
    case offscreen
    /// A press there would set off these, and the target is not among them or not all of them can be named.
    case other([JSONValue])
    /// The target changed, or something is there that the reader cannot see, as in a closed shadow root.
    case unknown
    /// The point belongs to a frame, and frames of its kind were not measured.
    case frame
}

enum PointerUse: String, Sendable {
    case press, drop, wheel
    /// Looks for a field to type into. Nothing else may act there.
    case type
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
    private static let maxInnerNodes = 20, maxHosts = 100

    func point(
        at spec: [String: JSONValue], for use: PointerUse, _ verdicts: BrowserVerdicts, in document: PageDocument,
        until deadline: Moment
    ) async throws(CDPFailure) -> Pointing {
        let found = try await read("aim", [.object(spec), .string(use.rawValue)], in: document, until: deadline)
        if let problem = found["problem"] { return Self.pointing(problem, found) }
        guard let token = found["token"]?.string, let judged = found["judged"]?.string, let also = Self.tokens(found["also"]), let frame = found["frame"]?.string,
              let x = found["x"]?.number, let y = found["y"]?.number, let column = found["column"]?.int, let row = found["row"]?.int
        else { return .unknown }
        guard verdicts.allows(frame: frame) else { return .frame }
        guard let hosts = try await hosts(found["hosts"], in: document, until: deadline),
              try await hideNothing(askAbout(hosts), until: deadline)
        else { return .unknown }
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
            token: token, judged: judged, also: also, x: x, y: y, column: column, row: row, node: node, hosts: hosts, frame: frameID,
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
            let roots = askAbout(aim.hosts)
            let now = try await read(
                "confirm", [.string(aim.token), .number(aim.x), .number(aim.y), .string(use.rawValue), .string(aim.judged)],
                in: document, until: deadline
            )
            if let problem = now["problem"] { return Self.pointing(problem, now) }
            guard let frame = now["frame"]?.string else { return .unknown }
            guard verdicts.allows(frame: frame) else { return .frame }
            var node: Int?
            if let seen { node = try await nodeNumber(seen, until: deadline) }
            guard try await hideNothing(roots, until: deadline) else { return .unknown }
            guard Self.tokens(now["also"]) == aim.also else { return .unknown }
            if now["moved"]?.bool == false, node == aim.node {
                aim.condition = now["condition"]?.string
                aim.around = [Around(now["around"])] + (now["alsoAround"]?.array ?? []).map { Around($0) }
                return .met(aim)
            }
            let again = try await point(
                at: ["token": .string(aim.token), "x": .number(aim.x), "y": .number(aim.y)], for: use, verdicts, in: document,
                until: deadline
            )
            guard case .met(let next) = again else { return again }
            guard next.judged == aim.judged, next.also == aim.also else { return .unknown }
            aim = next
        }
        return .unknown
    }

    static func tokens(_ list: JSONValue?) -> [String]? {
        guard let list = list?.array else { return nil }
        let tokens = list.compactMap(\.string)
        return tokens.count == list.count ? tokens : nil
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

    // MARK: Closed shadow roots

    /// Handles of the possible hosts that the reader listed last. Nil when there are too many or none can be had.
    func hosts(_ count: JSONValue?, in document: PageDocument, until deadline: Moment) async throws(CDPFailure) -> [String]? {
        guard let count = count?.int, count <= Self.maxHosts else { return nil }
        let calls = (0..<count).map { index in
            send("Runtime.callFunctionOn", Self.invocation("hostNode", [.number(Double(index))], document, byValue: false))
        }
        var handles: [String] = []
        for call in calls {
            guard let handle = try await connection.answer(to: call, until: deadline)["result"]?["objectId"]?.string else { return nil }
            handles.append(handle)
        }
        return handles
    }

    private func askAbout(_ hosts: [String]) -> [CDPCall] { hosts.map { send("DOM.describeNode", ["objectId": .string($0)]) } }

    /// Whether none of the hosts has a closed shadow root. What waits in one cannot be judged.
    private func hideNothing(_ questions: [CDPCall], until deadline: Moment) async throws(CDPFailure) -> Bool {
        for question in questions {
            guard let node = try await connection.answer(to: question, until: deadline)["node"] else { return false }
            if node["shadowRoots"]?.array?.contains(where: { $0["shadowRootType"] == "closed" }) == true { return false }
        }
        return true
    }

    /// The same for an element that the pointer cannot reach yet.
    func hidesNothing(around token: String, in document: PageDocument, until deadline: Moment) async throws(CDPFailure) -> Bool {
        let count = try await read("hosts", [.string(token)], in: document, until: deadline)
        guard let hosts = try await hosts(count, in: document, until: deadline) else { return false }
        return try await hideNothing(askAbout(hosts), until: deadline)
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

    /// The focused element. `isKnown` is false when a closed shadow root hides what is focused or what is
    /// around it, or when a key could set off another control around it.
    func focus(in document: PageDocument, until deadline: Moment) async throws(CDPFailure) -> (token: String?, isKnown: Bool) {
        let focused = try await read("focused", in: document, until: deadline)
        guard let token = focused["token"]?.string else { return (nil, true) }
        guard focused["isClear"]?.bool == true else { return (token, false) }
        guard let hosts = try await hosts(focused["hosts"], in: document, until: deadline) else { return (token, false) }
        return (token, try await hideNothing(askAbout(hosts), until: deadline))
    }
}
