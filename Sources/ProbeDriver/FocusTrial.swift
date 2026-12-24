import CoreGraphics
import Foundation

/// How the click of a trial differs from the baseline. The baseline is one click that names window B, on its
/// covered canvas while A is key; every variant of `causes` differs in exactly one of these factors from the
/// variant it is compared with.
struct FocusShape: Equatable {
    /// What makes B key before the click that counts.
    enum Acquire: String { case none, primer, axMain, axFocusedWindow }
    enum Source: String { case privateState, hidSystemState, combinedSessionState }
    /// How the event says where it belongs. CGEvent has no public field for the window that AppKit reads: a
    /// click built by it reaches the app without a window, whatever its fields for the window under the pointer say.
    enum Address: String { case window, pointInWindow, globalPoint }

    var acquire = Acquire.none
    var acceptsFirstMouse = false
    var clickState = 1
    var address = Address.window
    var timestamped = false
    var source = Source.privateState
    var holdMs = 0
    var movedFirst = false
    /// The point is not covered by A.
    var exposed = false
    /// The Command key held in the event. The application sees it, so this is there for the diagnosis.
    var command = false
    var rightButton = false

    /// One single click that works on any view. A primer clicks twice where the first click is accepted, and
    /// a click state of 2 is a double click for the app. A click without its window is there for the diagnosis.
    /// The other two are properties of the target.
    var canBeRecipe: Bool {
        acquire != .primer && clickState == 1 && address == .window && !acceptsFirstMouse && !exposed && !command && !rightButton
    }

    /// In the order in which a survey runs them.
    static let causes: [(name: String, shape: FocusShape)] = [
        ("baseline", FocusShape()),
        ("firstMouse", FocusShape(acceptsFirstMouse: true)),
        ("keyPrimer", FocusShape(acquire: .primer)),
        ("keyAXMain", FocusShape(acquire: .axMain)),
        ("keyAXFocusedWindow", FocusShape(acquire: .axFocusedWindow)),
        ("clickState2", FocusShape(clickState: 2)),
        ("timestamped", FocusShape(timestamped: true)),
        ("hidSource", FocusShape(source: .hidSystemState)),
        ("sessionSource", FocusShape(source: .combinedSessionState)),
        ("heldDown", FocusShape(holdMs: 60)),
        ("movedFirst", FocusShape(movedFirst: true)),
        ("exposed", FocusShape(exposed: true)),
        ("noWindow", FocusShape(address: .pointInWindow)),
        ("globalPoint", FocusShape(address: .globalPoint)),
        ("globalPointFirstMouse", FocusShape(acceptsFirstMouse: true, address: .globalPoint)),
        ("globalPointKeyAXMain", FocusShape(acquire: .axMain, address: .globalPoint)),
        ("command", FocusShape(command: true)),
        ("commandFirstMouse", FocusShape(acceptsFirstMouse: true, command: true)),
    ]

    /// The variant that differs from this one in one factor; the baseline where nothing is given.
    static let comparedWith = [
        "globalPoint": "noWindow", "globalPointFirstMouse": "globalPoint", "globalPointKeyAXMain": "globalPoint",
        "commandFirstMouse": "command",
    ]
}

enum FocusRestore: String, CaseIterable { case axMain, axRaise, axFocusedWindow }

struct FocusVariant: Equatable {
    var name: String
    var shape: FocusShape
    var restore: FocusRestore
}

/// A point in window B: in the global space of CoreGraphics, in the window from its lower left corner as
/// AppKit counts, and from the upper left corner of its frame as an event that names its window counts.
struct FocusSpot: Equatable {
    let window: Int
    let global: CGPoint
    let local: CGPoint
    let fromTop: CGPoint

    func moved(by dx: CGFloat) -> FocusSpot {
        FocusSpot(window: window, global: CGPoint(x: global.x + dx, y: global.y),
                  local: CGPoint(x: local.x + dx, y: local.y), fromTop: CGPoint(x: fromTop.x + dx, y: fromTop.y))
    }

    /// The middle of the part of B's canvas that A covers, and of the part to the right of A.
    static func find(in layout: ProbeEvent) throws(FocusMissing) -> (covered: FocusSpot, exposed: FocusSpot) {
        guard let windows = layout.fields["windows"] as? [String: [String: Any]],
              let a = windows["A"].flatMap({ rect($0["frame"]) }), let b = windows["B"],
              let number = b["number"] as? Int, let frame = rect(b["frame"]), let canvas = rect(b["canvas"])
        else {
            throw FocusMissing("layout: \(layout.string("error") ?? "the frame of A, or number, frame or canvas of B, is missing")")
        }
        let covered = canvas.intersection(a)
        let exposed = CGRect(x: a.maxX, y: canvas.minY, width: canvas.maxX - a.maxX, height: canvas.height)
        guard !covered.isNull, covered.width > 20, covered.height > 20, canvas.maxX - a.maxX > 20 else {
            throw FocusMissing(
                "layout: more than 20 points of B's canvas \(canvas) must lie under A \(a) and more than 20 to its right")
        }
        return (middle(of: covered, number, frame), middle(of: exposed, number, frame))
    }

    /// Near a corner of B's canvas, or the middle of its button "Press", a view of another kind.
    enum Place: String, CaseIterable { case topLeft, topRight, bottomLeft, bottomRight, button }

    static func find(_ place: Place, in layout: ProbeEvent) throws(FocusMissing) -> FocusSpot {
        guard let b = (layout.fields["windows"] as? [String: [String: Any]])?["B"], let number = b["number"] as? Int,
              let frame = rect(b["frame"]), let canvas = rect(b["canvas"]), let button = rect(b["button"])
        else { throw FocusMissing("layout: number, frame, canvas or button of B is missing") }
        let inner = canvas.insetBy(dx: 10, dy: 10)
        func corner(_ x: CGFloat, _ y: CGFloat) -> CGRect { CGRect(x: x, y: y, width: 0, height: 0) }
        let target = switch place {
        case .topLeft: corner(inner.minX, inner.minY)
        case .topRight: corner(inner.maxX, inner.minY)
        case .bottomLeft: corner(inner.minX, inner.maxY)
        case .bottomRight: corner(inner.maxX, inner.maxY)
        case .button: button
        }
        return middle(of: target, number, frame)
    }

    private static func middle(of r: CGRect, _ window: Int, _ frame: CGRect) -> FocusSpot {
        let point = CGPoint(x: r.midX.rounded(), y: r.midY.rounded())
        return FocusSpot(window: window, global: point,
                         local: CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y),
                         fromTop: CGPoint(x: point.x - frame.minX, y: point.y - frame.minY))
    }

    static func rect(_ value: Any?) -> CGRect? {
        guard let r = value as? [String: Double], let x = r["x"], let y = r["y"], let w = r["w"], let h = r["h"]
        else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

/// The condition that kept the gate from measuring.
struct FocusMissing: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) { self.description = description }
}

/// Looks until something is found: at once, after every change, and a last time when `changes` ends.
@MainActor
struct FocusSearch<Found: Sendable> {
    let result: Result<Found, FocusMissing>
    let looks: Int
    /// What the first look lacked, also when a later one succeeded.
    let first: FocusMissing?

    init(_ changes: AsyncStream<Void>, _ look: () async -> Result<Found, FocusMissing>) async {
        var latest = await look(), count = 1
        first = if case .failure(let missing) = latest { missing } else { nil }
        var next = changes.makeAsyncIterator(), isOpen = true
        while case .failure = latest, isOpen {
            isOpen = await next.next() != nil
            latest = await look()
            count += 1
        }
        (result, looks) = (latest, count)
    }
}

/// What a trial needs from ProbeTarget. `TargetSession` is the real one.
@MainActor
protocol FocusStage: AnyObject {
    var mark: Int { get }
    func events(since mark: Int) -> ArraySlice<ProbeEvent>
    func waitFor(from: Int, timeout: Double, _ predicate: @escaping (ProbeEvent) -> Bool) async -> ProbeEvent?
    func request(_ command: [String: Any], timeout: Double) async -> ProbeEvent?
}

extension TargetSession: FocusStage {}

enum FocusAX { case main(String), raise(String), focusedWindow(String), pressCommandButton, pressToolbarItem, pressCheckBox }

/// A control of B without a target of its own.
enum FocusControl: String {
    case button, toolbar, checkBox

    var step: FocusAX {
        switch self {
        case .button: .pressCommandButton
        case .toolbar: .pressToolbarItem
        case .checkBox: .pressCheckBox
        }
    }
}

/// What a trial does. `LiveFocusHands` posts tagged events to ProbeTarget only and calls accessibility.
@MainActor
protocol FocusHands: AnyObject {
    /// The clock of the `t` field in the events of ProbeTarget: seconds since the Mac started.
    var now: Double { get }
    func click(_ shape: FocusShape, at spot: FocusSpot) async -> Bool
    func scroll(at spot: FocusSpot, namesWindow: Bool) -> Bool
    /// The title of the main window as accessibility tells it, also while the app is not active.
    func mainWindow() async -> String?
    func hover(at spot: FocusSpot) -> Bool
    /// The AXError code, 0 for success. It never blocks the main thread.
    func ax(_ step: FocusAX) async -> Int32
}

/// What the events of ProbeTarget since the start of a trial say. Times are those of ProbeTarget.
struct FocusFacts {
    var deliveries = 0
    var wrongWindowClicks = 0
    var misplacedClicks = 0
    var arrivedUps = 0
    /// Every press with the tag that ProbeTarget got: its window, "none" if it names none, and its point there.
    var presses: [(window: String, x: Double, y: Double, isAtSpot: Bool)] = []
    /// The canvas of B got the press, at the point.
    var canvasPresses = 0
    var untaggedPresses = 0
    var keyChanges = 0
    var activations = 0
    var orderChanged = false
    var firstResponderChanged = false
    var aIsKey = true
    var lastLoss = 0
    /// How long A was not key, up to `now` if it still is not.
    var noKeyMs = 0.0

    init(_ events: ArraySlice<ProbeEvent>, before: ProbeEvent, spot: FocusSpot, now: Double) {
        let order = before.fields["order"] as? [String]
        let responder = Self.ofA("firstResponder", before) as? String
        var downs = 0, ups = 0, lostAt: Double?
        for event in events {
            let t = event.fields["t"] as? Double ?? now
            if let seen = event.fields["order"] as? [String], seen != order { orderChanged = true }
            switch event.kind {
            case "key":
                keyChanges += 1
                guard event.string("win") == "A" else { continue }
                aIsKey = event.bool("isKey") == true
                if !aIsKey, lostAt == nil {
                    lostAt = t
                    lastLoss = event.index
                } else if aIsKey, let since = lostAt {
                    noKeyMs += (t - since) * 1000
                    lostAt = nil
                }
            case "active":
                if event.bool("isActive") == true { activations += 1 }
            case "firstResponder":
                if event.string("win") == "A", event.string("role") != responder { firstResponderChanged = true }
            case "event" where event.bool("tagged") == false:
                if event.string("at") == "app", event.string("type") == "leftMouseDown" { untaggedPresses += 1 }
            case "event":
                let type = event.string("type")
                guard type == "leftMouseDown" || type == "leftMouseUp" else { continue }
                if event.string("at") == "app" {
                    let window = event.string("win") ?? "none"
                    if type == "leftMouseUp" {
                        arrivedUps += 1
                    } else {
                        presses.append((window, event.fields["x"] as? Double ?? -1, event.fields["y"] as? Double ?? -1,
                                        Self.isAt(spot, event)))
                    }
                    if type == "leftMouseDown", window != "B", window != "none" { wrongWindowClicks += 1 }
                } else if event.string("win") == "B" {
                    if !Self.isAt(spot, event) { misplacedClicks += 1 } else if type == "leftMouseDown" { downs += 1 } else { ups += 1 }
                }
            default: break
            }
        }
        if let lostAt { noKeyMs += max(0, now - lostAt) * 1000 }
        canvasPresses = downs
        // Half a click is no delivery, but a second half is already one too many.
        deliveries = downs == ups ? downs : max(downs, ups) > 1 ? max(downs, ups) : 0
    }

    /// Where the press ended. Swallowed: it reached window B at the point, and the canvas got no press.
    /// Half delivered: the canvas got the press and no release.
    enum Fate: String {
        case neverArrived, arrivedWithoutTag, arrivedWithoutWindow, arrivedInOtherWindow, misplaced, halfDelivered, swallowed,
             delivered
    }

    var fate: Fate {
        if presses.isEmpty { return untaggedPresses > 0 ? .arrivedWithoutTag : .neverArrived }
        if deliveries > 0 { return .delivered }
        if canvasPresses > 0 { return .halfDelivered }
        let inB = presses.filter { $0.window == "B" }
        if !inB.isEmpty { return misplacedClicks == 0 && inB.allSatisfy(\.isAtSpot) ? .swallowed : .misplaced }
        return wrongWindowClicks > 0 ? .arrivedInOtherWindow : .arrivedWithoutWindow
    }

    var pressDetail: [[String: Any]] { presses.map { ["win": $0.window, "x": $0.x, "y": $0.y] } }

    static func ofA(_ key: String, _ state: ProbeEvent) -> Any? { (state.fields[key] as? [String: Any])?["A"] }

    static func isAt(_ spot: FocusSpot, _ event: ProbeEvent) -> Bool {
        guard let x = event.fields["x"] as? Double, let y = event.fields["y"] as? Double else { return false }
        return abs(x - spot.local.x) <= 2 && abs(y - spot.local.y) <= 2
    }
}

struct FocusOutcome {
    var pass: Bool
    var metrics: [String: Double]
    var notMeasured: [String: String] = [:]
    var detail: [String: Any] = [:]
}

@MainActor
struct FocusTrial {
    /// A that is key again later than this after losing it does not count as restored.
    nonisolated static let leaseMs = 300.0
    /// How long an event or a focus change may take to arrive.
    static let signal = 0.3
    /// How long the window server is still watched after the last answer of ProbeTarget.
    static let settle = 0.05

    let stage: any FocusStage
    let hands: any FocusHands
    let before: ProbeEvent
    let spot: FocusSpot
    var server: (any ServerWatch)?
    /// Records a missed bound. Nil in a variant that is not expected to pass.
    let miss: (([String: Double]) -> Void)?

    /// Click B, give the focus back to A, and say what happened. A has the focus again when this returns.
    func click(_ variant: FocusVariant) async -> FocusOutcome {
        let start = stage.mark, began = hands.now
        server?.start()
        var reported: Set<String> = []
        func report(_ name: String, _ value: Double) {
            if reported.insert(name).inserted { miss?([name: value]) }
        }
        func look() -> FocusFacts {
            let facts = FocusFacts(stage.events(since: start), before: before, spot: spot, now: hands.now)
            if facts.deliveries > 1 { report("deliveries", Double(facts.deliveries)) }
            if facts.wrongWindowClicks > 0 { report("wrongWindowClicks", Double(facts.wrongWindowClicks)) }
            if facts.orderChanged { report("orderChanged", 1) }
            if facts.firstResponderChanged { report("firstResponderChanged", 1) }
            if facts.noKeyMs > Self.leaseMs { report("restoredToA", 0) }
            return facts
        }

        var clicks = 1, acquireError: Int32 = 0, posted = true
        switch variant.shape.acquire {
        case .none: break
        case .primer:
            clicks = 2
            posted = await hands.click(variant.shape, at: spot)
            await arrival(of: "leftMouseUp", from: start)
        case .axMain, .axFocusedWindow:
            acquireError = await hands.ax(variant.shape.acquire == .axMain ? .main("B") : .focusedWindow("B"))
            _ = await stage.waitFor(from: start, timeout: Self.signal) { Self.becameKey("B", $0) }
        }
        _ = look()

        let clicked = stage.mark
        posted = await hands.click(variant.shape, at: spot) && posted
        await arrival(of: "leftMouseUp", from: clicked)
        _ = look()

        let restoreError = await hands.ax(variant.restore.step)
        var facts = look()
        if !facts.aIsKey {
            let left = max(0, Self.leaseMs - facts.noKeyMs) / 1000
            _ = await stage.waitFor(from: facts.lastLoss, timeout: left) { Self.becameKey("A", $0) }
            facts = look()
            if !facts.aIsKey {
                _ = await stage.waitFor(from: facts.lastLoss, timeout: 2) { Self.becameKey("A", $0) }
                facts = look()
            }
        }
        // A click that is still under way would take the focus after the trial, so its effect is awaited here.
        if facts.arrivedUps < clicks {
            await arrival(of: "leftMouseUp", from: stage.mark, timeout: 1)
            _ = look()
        }

        let after = await stage.request(["cmd": "state"], timeout: 3)
        facts = look()
        if let after {
            let end = after.fields["t"] as? Double ?? hands.now
            facts = FocusFacts(stage.events(since: start), before: before, spot: spot, now: end)
        }
        let orders = await orders(since: start, began: began)
        let fate = FocusFacts(stage.events(since: clicked), before: before, spot: spot, now: hands.now).fate
        let isBack = after?.string("key") == "A" && after?.bool("active") == true && facts.aIsKey
        var metrics: [String: Double] = [
            "deliveries": Double(facts.deliveries),
            "restoredToA": isBack && facts.noKeyMs <= Self.leaseMs ? 1 : 0,
            "orderChanged": facts.orderChanged ? 1 : 0,
            "noKeyMs": facts.noKeyMs,
            "wrongWindowClicks": Double(facts.wrongWindowClicks),
            "firstResponderChanged": facts.firstResponderChanged ? 1 : 0,
        ]
        var notMeasured: [String: String] = [:]
        if let served = orders?.served, served.reads > 1, let a = number(of: "A"), let b = number(of: "B") {
            // The order may still be that of the trial before, so it is compared with the one A must have.
            let expected = (before.fields["order"] as? [String])?.joined()
            let changed = served.story(windowNames, since: began).contains { $0.order != expected }
            metrics["serverOrderChanged"] = changed ? 1 : 0
            metrics["serverBInFrontMs"] = served.msInFront(b, of: a).atMost
            // The application's own list missed changes that the window server showed (2026-12-25).
            if changed { metrics["orderChanged"] = 1 }
        } else if !facts.orderChanged {
            metrics["orderChanged"] = nil
            notMeasured["orderChanged"] = "the list of the window server was not read"
        }
        if let after, let was = FocusFacts.ofA("selection", before) as? [Int],
           let new = FocusFacts.ofA("selection", after) as? [Int]
        {
            metrics["selectionChanged"] = was == new ? 0 : 1
        } else {
            notMeasured["selectionChanged"] = "ProbeTarget did not report the selection"
        }
        for (name, good) in Self.wanted where metrics[name].map({ $0 != good }) == true { report(name, metrics[name]!) }
        // A recipe has to work: there only the result counts, and the error of a call goes into the detail. A
        // variant of the diagnosis whose call failed was not tried and did not lose.
        if miss == nil {
            func untried(_ names: [String], _ why: String) {
                for name in names {
                    metrics[name] = nil
                    notMeasured[name] = why
                }
            }
            if !posted {
                untried(["deliveries"], "the click could not be created")
            } else if [.neverArrived, .arrivedWithoutTag].contains(fate) {
                untried(["deliveries"], "no press with the tag reached ProbeTarget (\(fate.rawValue))")
            }
            if acquireError != 0 { untried(["deliveries"], "the accessibility call on B failed (\(acquireError))") }
            if restoreError != 0 {
                untried(["restoredToA", "noKeyMs"], "the accessibility call on A failed (\(restoreError))")
            }
        }
        let pass = Self.wanted.allSatisfy { metrics[$0.key] == $0.value }

        await giveBack(after)
        if !pass { await Task.yield() }
        return FocusOutcome(pass: pass, metrics: metrics, notMeasured: notMeasured, detail: [
            "acquireError": Int(acquireError), "restoreError": Int(restoreError), "posted": posted, "fate": fate.rawValue,
            "presses": facts.pressDetail,
            "arrivedUps": facts.arrivedUps, "misplacedClicks": facts.misplacedClicks, "keyChanges": facts.keyChanges,
            "orders": orders?.detail ?? [:], "ownOrderChanged": facts.orderChanged,
            "restoredLate": isBack && facts.noKeyMs > Self.leaseMs,
        ])
    }

    /// Scroll or hover over B, which must arrive once and leave the key window alone.
    func pointer(_ type: String, namesWindow: Bool = true) async -> FocusOutcome {
        let start = stage.mark, began = hands.now
        server?.start()
        let posted = type == "scrollWheel" ? hands.scroll(at: spot, namesWindow: namesWindow) : hands.hover(at: spot)
        _ = await stage.waitFor(from: start, timeout: Self.signal) { Self.isAtCanvas(type, $0) }
        let after = await stage.request(["cmd": "state"], timeout: 3)
        let orders = await orders(since: start, began: began)
        let events = stage.events(since: start)
        let facts = FocusFacts(events, before: before, spot: spot, now: hands.now)
        let metrics = [
            "deliveries": Double(events.filter { Self.isAtCanvas(type, $0) }.count),
            "keyChanges": Double(facts.keyChanges),
        ]
        let arrived = events.filter { $0.string("at") == "app" && $0.string("type") == type && $0.bool("tagged") == true }
        let outcome = judge(metrics, wanted: ["deliveries": 1, "keyChanges": 0],
                            detail: ["posted": posted, "arrivedIn": arrived.map { $0.string("win") ?? "none" },
                                     "orders": orders?.detail ?? [:]])
        await giveBack(after)
        return outcome
    }

    /// Presses, through accessibility, a button of B that has no target of its own.
    func command(_ control: FocusControl = .button) async -> FocusOutcome {
        let start = stage.mark, began = hands.now
        server?.start()
        let error = await hands.ax(control.step)
        _ = await stage.waitFor(from: start, timeout: Self.signal) { $0.kind == "command" }
        let after = await stage.request(["cmd": "state"], timeout: 3)
        let orders = await orders(since: start, began: began)
        let events = stage.events(since: start)
        let facts = FocusFacts(events, before: before, spot: spot, now: hands.now)
        let receivers = events.filter { $0.kind == "command" }.map { $0.string("win") ?? "none" }
        if error != 0 {
            if facts.keyChanges > 0 { miss?(["keyChanges": Double(facts.keyChanges)]) }
            await giveBack(after)
            let why = "the accessibility call on the control failed (\(error))"
            return FocusOutcome(
                pass: false, metrics: ["pressed": 0, "keyChanges": Double(facts.keyChanges)],
                notMeasured: ["commandsInPressedWindow": why, "commandsInKeyWindow": why], detail: ["receivers": receivers])
        }
        let outcome = judge(
            [
                "pressed": 1,
                "commandsInPressedWindow": Double(receivers.filter { $0 == "B" }.count),
                "commandsInKeyWindow": Double(receivers.filter { $0 == "A" }.count),
                "keyChanges": Double(facts.keyChanges),
            ],
            wanted: ["pressed": 1, "commandsInPressedWindow": 1, "commandsInKeyWindow": 0, "keyChanges": 0],
            detail: ["receivers": receivers, "orders": orders?.detail ?? [:]])
        await giveBack(after)
        return outcome
    }

    var windowNames: [Int: String] {
        let numbers = before.fields["windowNumbers"] as? [String: Int] ?? [:]
        return Dictionary(numbers.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func number(of window: String) -> Int? { (before.fields["windowNumbers"] as? [String: Int])?[window] }

    /// Ends the watch and puts both lists side by side: that of the window server and the application's own.
    /// `against` counts the reports of the application that name another order than the window server did
    /// during the whole time around them, so a list that no longer follows the screen shows itself.
    /// With `goesOn` the watch is not over yet.
    func orders(
        since start: Int, began: Double, settle: Double = settle, goesOn: Bool = false
    ) async -> (served: ServerOrder, detail: [String: Any])? {
        guard let served = goesOn ? await server?.look(settle: settle) : await server?.stop(settle: settle) else { return nil }
        func ms(_ seconds: Double) -> Double { (seconds * 10_000).rounded() / 10 }
        let names = windowNames, story = served.story(names, since: began)
        var own: [[String: Any]] = [], reports = 0, against = 0
        for event in stage.events(since: start) {
            guard let order = (event.fields["order"] as? [String])?.joined(), let t = event.fields["t"] as? Double else { continue }
            reports += 1
            if own.last?["order"] as? String != order { own.append(["ms": ms(t - began), "order": order, "at": event.kind]) }
            if let around = served.stretches.first(where: { $0.firstEnd <= t && t <= $0.lastStart }),
               around.windows.compactMap({ names[$0] }).joined() != order { against += 1 }
        }
        var detail: [String: Any] = [
            "server": story.map { ["ms": ($0.ms * 10).rounded() / 10, "order": $0.order] as [String: Any] }, "own": own,
            "serverChanged": story.count > 1, "reports": reports, "against": against, "reads": served.reads,
            "longestGapMs": (served.longestGapMs * 10).rounded() / 10, "lateGapMs": (served.lateGapMs * 10).rounded() / 10,
        ]
        if let a = number(of: "A"), let b = number(of: "B") {
            let time = served.msInFront(b, of: a)
            detail["bInFrontMs"] = [(time.seen * 10).rounded() / 10, (time.atMost * 10).rounded() / 10]
        }
        return (served, detail)
    }

    /// Whatever a trial did, the next one finds A key and the windows in their order.
    private func giveBack(_ after: ProbeEvent?) async {
        let isKey = after?.string("key") == "A" && after?.bool("active") == true
        guard !isKey || after?.fields["order"] as? [String] != before.fields["order"] as? [String] else { return }
        let from = stage.mark
        _ = await stage.request(["cmd": "focus", "win": "A"], timeout: 3)
        if !isKey { _ = await stage.waitFor(from: from, timeout: 2) { Self.becameKey("A", $0) } }
    }

    private func judge(_ metrics: [String: Double], wanted: [String: Double], detail: [String: Any]) -> FocusOutcome {
        for (name, good) in wanted where metrics[name] != good { miss?([name: metrics[name]!]) }
        return FocusOutcome(pass: metrics == wanted, metrics: metrics, detail: detail)
    }

    func arrival(of type: String, from: Int, timeout: Double = signal) async {
        _ = await stage.waitFor(from: from, timeout: timeout) {
            $0.kind == "event" && $0.string("at") == "app" && $0.string("type") == type && $0.bool("tagged") == true
        }
    }

    /// Every value a click must have; how long A was not key is judged over the series.
    private static let wanted: [String: Double] = [
        "deliveries": 1, "restoredToA": 1, "orderChanged": 0, "wrongWindowClicks": 0, "firstResponderChanged": 0,
        "selectionChanged": 0,
    ]

    private nonisolated static func becameKey(_ window: String, _ event: ProbeEvent) -> Bool {
        event.kind == "key" && event.string("win") == window && event.bool("isKey") == true
    }

    nonisolated static func isAtCanvas(_ type: String, _ event: ProbeEvent) -> Bool {
        event.kind == "event" && event.string("at") == "canvas" && event.string("win") == "B"
            && event.string("type") == type && event.bool("tagged") == true
    }
}

extension FocusRestore {
    var step: FocusAX {
        switch self {
        case .axMain: .main("A")
        case .axRaise: .raise("A")
        case .axFocusedWindow: .focusedWindow("A")
        }
    }
}
