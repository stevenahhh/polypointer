import AppKit
import Foundation

/// `focus-gate --self-test`: the trials of this gate against a simulated ProbeTarget with its own clock.
@MainActor
enum FocusGateChecks {
    static func run() async -> Int32 {
        var failed = 0, count = 0
        func check(_ name: String, _ holds: Bool) {
            count += 1
            if !holds {
                failed += 1
                Run.say("FAILED: \(name)")
            }
        }
        func click(
            _ shape: String = "keyPrimer", restore: FocusRestore = .axMain, mustPass: Bool = true, _ change: (SimulatedTarget) -> Void = { _ in }
        ) async -> (FocusOutcome, missed: [String], SimulatedTarget) {
            let target = SimulatedTarget()
            change(target)
            let found = FocusShape.causes.first { $0.name == shape }!.shape
            target.acceptsFirstMouse = found.acceptsFirstMouse
            var missed: [String] = []
            let trial = FocusTrial(
                stage: target, hands: target, before: target.state(), spot: target.spot, server: target,
                miss: mustPass ? { missed += $0.keys } : nil)
            let outcome = await trial.click(FocusVariant(name: shape, shape: found, restore: restore))
            return (outcome, missed, target)
        }

        // The diagnosis: the simulated target swallows the first click on a window that is not key.
        let baseline = await click("baseline")
        check("a swallowed click is no delivery", baseline.0.metrics["deliveries"] == 0 && !baseline.0.pass)
        check("a swallowed click still restores A", baseline.0.metrics["restoredToA"] == 1)
        check("a swallowed click is reported", baseline.missed == ["deliveries"])
        for name in ["firstMouse", "keyPrimer", "keyAXMain", "keyAXFocusedWindow"] {
            let passing = await click(name)
            check("\(name) delivers once", passing.0.pass && passing.missed.isEmpty)
        }
        let plain = FocusShape.causes[0].shape
        func counterpart(_ name: String) -> FocusShape {
            FocusShape.causes.first { $0.name == FocusShape.comparedWith[name] }?.shape ?? plain
        }
        for (name, shape) in FocusShape.causes.dropFirst() {
            check("\(name) differs from its counterpart in one factor", factors(shape, counterpart(name)) == 1)
        }

        for (name, shape) in FocusShape.causes.dropFirst() {
            let own = ["clickState2", "noWindow", "globalPoint", "timestamped", "hidSource", "sessionSource", "command"].contains(name)
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let differing = zip(traits(type, counterpart(name)), traits(type, shape)).filter { $0 != $1 }.count
                check("the event of \(name) differs in \(own ? "one trait" : "none")", differing == (own ? 1 : 0))
            }
        }

        let rules = (try? Data(contentsOf: URL(fileURLWithPath: "Gates/thresholds.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let support = ((rules?["gates"] as? [String: Any])?["same-app-focus"] as? [String: Any])?["causeSupport"] as? [String: Any]
        let pairs = FocusShape.causes.dropFirst().map { [FocusShape.comparedWith[$0.name] ?? "baseline", $0.name] }
        check("the checker knows the pairs that differ in one factor (run this in the root of the package)",
              (support?["pairs"] as? [[String]]).map(Set.init) == Set(pairs))

        let aimed = LiveFocusHands.event(.leftMouseDown, plain, aim, tag: 4242)
        check("a click names its window and its point there",
              aimed.flatMap { NSEvent(cgEvent: $0) }?.windowNumber == aim.window && aimed?.location == aim.fromTop)
        let nowhere = await click("globalPointKeyAXMain", mustPass: false)
        check("a click without a window is lost even while B is key", nowhere.0.detail["fate"] as? String == "arrivedWithoutWindow")

        for (names, window, point) in [(true, aim.window, aim.fromTop), (false, 0, aim.global)] {
            let scroll = LiveFocusHands.scroll(aim, namesWindow: names, tag: 4242)
            let read = scroll.flatMap { NSEvent(cgEvent: $0) }
            check("a scroll, names its window \(names)", read?.type == .scrollWheel && read?.windowNumber == window
                && scroll?.location == point && read?.scrollingDeltaY == -3 && scroll?.getIntegerValueField(.eventSourceUserData) == 4242)
        }
        let unnamed = SimulatedTarget()
        let nowhereScroll = await FocusTrial(
            stage: unnamed, hands: unnamed, before: unnamed.state(), spot: unnamed.spot, server: unnamed, miss: nil).pointer("scrollWheel", namesWindow: false)
        check("a scroll without a window is no delivery", nowhereScroll.metrics["deliveries"] == 0)

        checkServerOrder(check)
        let seen = await click { $0.clickRaisesB = true }
        let lists = seen.0.detail["orders"] as? [String: Any]
        check("both lists show B in front for a moment, with the time",
              seen.0.metrics["serverOrderChanged"] == 1 && (seen.0.metrics["serverBInFrontMs"] ?? 0) >= 16
                  && lists?["against"] as? Int == 0 && (lists?["server"] as? [[String: Any]])?.compactMap { $0["order"] as? String } == ["ABC", "BAC", "ABC"])
        let deaf = await click {
            $0.clickRaisesB = true
            $0.listIsBlind = true
        }
        check("a change that only the window server shows is a changed order, and the blind list shows itself",
              !deaf.0.pass && deaf.0.metrics["orderChanged"] == 1 && deaf.0.detail["ownOrderChanged"] as? Bool == false
                  && ((deaf.0.detail["orders"] as? [String: Any])?["against"] as? Int ?? 0) > 0)

        let ready = SimulatedTarget().state()
        check("a trial does not start while the window server still has B in front",
              FocusGate.preconditions(ready, pid: 1, serverHasAInFront: true)["aFront"] == true
                  && FocusGate.preconditions(ready, pid: 1, serverHasAInFront: false)["aFront"] == false)
        let stale = await click {
            $0.serverStaysBehind = true
        }
        check("B in front from the first reading to the last is a changed order", stale.0.metrics["orderChanged"] == 1)
        let unread = await click { $0.serverIsSilent = true }
        check("without the list of the window server no click passes",
              !unread.0.pass && unread.0.metrics["orderChanged"] == nil && unread.0.notMeasured["orderChanged"] != nil)

        // What must never count as a success.
        let late = await click { $0.stallMs = 400 }
        check("a late restore fails", !late.0.pass && late.0.metrics["restoredToA"] == 0)
        check("a late restore is reported", late.missed.contains("restoredToA") && late.0.detail["restoredLate"] as? Bool == true)
        check("the time without focus is that of the target", (late.0.metrics["noKeyMs"] ?? 0) >= 400)
        let stuck = await click { $0.restoreWorks = false }
        check("a restore without effect fails", !stuck.0.pass && stuck.missed == ["restoredToA"])
        check("A has the focus again after a failed restore", stuck.2.key == "A")
        let twice = await click { $0.doubles = true }
        check("a click delivered twice fails", !twice.0.pass && twice.missed.contains("deliveries"))
        let raised = await click { $0.clickRaisesB = true }
        check("an order that changed for a moment fails",
              !raised.0.pass && raised.missed == ["orderChanged"] && raised.2.order == ["A", "B", "C"])
        let left = await click(mustPass: false) {
            $0.clickRaisesB = true
            $0.restoreKeepsOrder = true
        }
        check("A is in front again after a variant that raised B", !left.0.pass && left.2.order.first == "A")
        let selection = await click { $0.restoreSelects = true }
        check("a changed selection fails", !selection.0.pass && selection.missed == ["selectionChanged"])
        let responder = await click { $0.restoreMovesResponder = true }
        check("a changed first responder fails", !responder.0.pass && responder.missed == ["firstResponderChanged"])
        let wrong = await click { $0.clicksLandInA = true }
        check("a click into the window of the person fails", !wrong.0.pass && wrong.missed.contains("wrongWindowClicks"))
        let misplaced = await click { $0.offset = 40 }
        check("a click at another point is no delivery", misplaced.0.metrics["deliveries"] == 0)
        let delayed = await click("baseline") { $0.delaysClicks = true }
        check("a click that arrives after the restore counts in its own trial",
              delayed.0.metrics["restoredToA"] == 0 && delayed.missed.contains("restoredToA") && delayed.2.key == "A")
        let silent = await click { $0.answersState = false }
        check("a target that stops answering is not a success",
              !silent.0.pass && silent.0.metrics["restoredToA"] == 0 && silent.0.notMeasured["selectionChanged"] != nil)

        for (fate, change) in [
            ("swallowed", { _ in }), ("neverArrived", { $0.dropsClicks = true }), ("arrivedWithoutWindow", { $0.losesWindow = true }),
            ("arrivedInOtherWindow", { $0.clicksLandInA = true }), ("misplaced", { $0.offset = 40; $0.acceptsFirstMouse = true }),
            ("misplaced", { $0.offset = 40 }), ("misplaced", { $0.offset = 400; $0.acceptsFirstMouse = true }),
            ("halfDelivered", { $0.losesRelease = true; $0.acceptsFirstMouse = true }),
        ] as [(String, (SimulatedTarget) -> Void)] {
            let lost = SimulatedTarget()
            change(lost)
            let outcome = await FocusTrial(stage: lost, hands: lost, before: lost.state(), spot: lost.spot, server: lost, miss: nil)
                .click(FocusVariant(name: "baseline", shape: plain, restore: .axMain))
            check("a lost click says that it was \(fate)", !outcome.pass && outcome.detail["fate"] as? String == fate)
            check("\(fate): the log says where the press was",
                  ((outcome.detail["presses"] as? [[String: Any]])?.first?["x"] as? Double)
                      == (fate == "neverArrived" ? nil : lost.spot.local.x + lost.offset))
            check("\(fate): counts as a loss only if it arrived",
                  (outcome.metrics["deliveries"] == nil) == (fate == "neverArrived"))
        }
        let untried = await click("keyAXMain", mustPass: false) { $0.accessibilityFails = true }
        check("a variant whose accessibility calls failed was not measured",
              !untried.0.pass && untried.0.metrics["deliveries"] == nil && untried.0.metrics["restoredToA"] == nil
                  && untried.0.notMeasured["deliveries"] != nil && untried.0.notMeasured["restoredToA"] != nil)
        let broken = await click("keyAXMain") { $0.accessibilityFails = true }
        check("a recipe whose accessibility calls fail is a failure", !broken.0.pass && broken.missed.contains("restoredToA"))

        func trial(_ target: SimulatedTarget) -> FocusTrial {
            FocusTrial(stage: target, hands: target, before: target.state(), spot: target.spot, server: target, miss: nil)
        }
        for type in ["scrollWheel", "mouseMoved"] {
            check("\(type) arrives once", await trial(SimulatedTarget()).pointer(type).pass)
            let stealing = SimulatedTarget()
            stealing.pointerTakesKey = true
            check("\(type) that moves the focus fails", await !trial(stealing).pointer(type).pass)
            check("A has the focus again after \(type)", stealing.key == "A")
        }
        let sent = SimulatedTarget()
        check("a command that goes to the person's window fails", await !trial(sent).command().pass)
        let pulling = SimulatedTarget()
        pulling.pressTakesKey = true
        check("a pressed button that moves the focus fails", await !trial(pulling).command().pass)
        check("A has the focus again after a pressed button", pulling.key == "A")
        sent.commandStaysInB = true
        check("a command that stays in its window passes", await trial(sent).command().pass)
        sent.accessibilityFails = true
        let unpressed = await trial(sent).command()
        check("a button that was not pressed says nothing about its command",
              unpressed.metrics["pressed"] == 0 && unpressed.notMeasured["commandsInPressedWindow"] != nil)
        let survey = FocusGate.Options.parse(["--part", "survey"])
        check("a survey fits one batch and runs every case twice",
              survey.map { survey in
                  survey.planned == survey.cases.count && survey.planned <= 50 && survey.recipe == "survey"
                      && survey.cases.allSatisfy { one in survey.cases.filter { $0 == one }.count == 2 }
              } == true)
        let series = FocusGate.Options.parse(["--trials", "1000"])
        check("one run is one batch", series?.planned == 50 && series?.cases.allSatisfy { $0.sub == "recipe" } == true)
        check("one recipe trial in five meets a view that accepts the first click, the first one too",
              series?.cases.map(\.shape.acceptsFirstMouse) == [true, false, false, false, false])
        for (name, shape) in FocusShape.causes where FocusGate.Options.parse(["--recipe", "\(name)+axMain"]) != nil {
            let eager = SimulatedTarget()
            eager.acceptsFirstMouse = true
            let outcome = await trial(eager).click(FocusVariant(name: name, shape: shape, restore: .axMain))
            check("the recipe \(name) clicks once on a view that accepts the first click", outcome.pass)
        }
        check("the default recipe is allowed", FocusGate.Options.parse([])?.cases.isEmpty == false)
        for bad in [["--recipe", "firstMouse+axMain"], ["--recipe", "keyPrimer+axMain"], ["--recipe", "clickState2+axMain"],
                    ["--recipe", "noWindow+axMain"], ["--recipe", "globalPoint+axMain"], ["--recipe", "globalPointKeyAXMain+axMain"],
                    ["--recipe", "command+axMain"],
                    ["--recipe", "keyAXMain"], ["--trials", "0"], ["--stall-ms", "200"],
                    ["--part", "cause", "--variants", "nothing"], ["--part", "cause", "--passing", "nothing"], ["--part"]]
        {
            check("refuses \(bad.joined(separator: " "))", FocusGate.Options.parse(bad) == nil)
        }
        let layout = ProbeEvent(index: 0, fields: ["windows": [
            "A": ["number": 5, "frame": ["x": 100.0, "y": 100.0, "w": 400.0, "h": 300.0]],
            "B": ["number": 6, "frame": ["x": 160.0, "y": 40.0, "w": 400.0, "h": 300.0],
                  "canvas": ["x": 172.0, "y": 240.0, "w": 376.0, "h": 90.0]],
        ]])
        let spots = try? FocusSpot.find(in: layout)
        check("the covered point lies under A", spots?.covered.global == CGPoint(x: 336, y: 285))
        check("the exposed point lies beside A", spots?.exposed.global == CGPoint(x: 524, y: 285))
        check("the point in the window counts from its lower left", spots?.covered.local == CGPoint(x: 176, y: 55))

        // What the real command answered on windows that were never shown, so that JSON numbers are tried too.
        let real = #"{"windows":{"A":{"number":1,"frame":{"x":160,"y":872,"w":420,"h":377},"canvas":{"x":172,"y":1147,"w":396,"h":90}},"B":{"number":2,"frame":{"x":220,"y":812,"w":420,"h":377},"canvas":{"x":232,"y":1087,"w":396,"h":90}}}}"#
        func answered(_ json: String) -> ProbeEvent {
            ProbeEvent(index: 0, fields: (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:])
        }
        check("the layout of ProbeTarget has both points",
              (try? FocusSpot.find(in: answered(real)))?.exposed.global == CGPoint(x: 604, y: 1132))
        do {
            _ = try FocusSpot.find(in: answered(real.replacingOccurrences(of: #""x":160,"y":872,"w":420"#, with: #""x":160,"y":872,"w":500"#)))
            check("a canvas that A covers completely is refused", false)
        } catch {
            check("the refusal names both frames", error.description.contains("500.0") && error.description.contains("1087.0"))
        }
        for (name, changes, finds) in [("a change", 1, true), ("the limit", 0, true), ("the limit, in vain", 0, false)] {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            for _ in 0..<changes { continuation.yield() }
            if changes == 0 { continuation.finish() }
            var looks = 0
            let search = await FocusSearch(stream) { () -> Result<Int, FocusMissing> in
                looks += 1
                return looks > 1 && finds ? .success(looks) : .failure(FocusMissing("look \(looks)"))
            }
            check("looks again after \(name)", search.looks == 2 && (try? search.result.get()) == (finds ? 2 : nil))
            check("keeps what the first look lacked, after \(name)", search.first?.description == "look 1")
        }

        // One line that the checker refuses stops every update of the gate, so each case is held against its rules.
        let subs = ((rules?["gates"] as? [String: Any])?["same-app-focus"] as? [String: Any])?["subs"] as? [String: [String: Any]]
        var tried: [FocusGate.Case] = []
        for one in (survey?.cases ?? []) + (series?.cases ?? []) where !tried.contains(one) {
            tried.append(one)
            let rule = subs?[one.sub] ?? [:], name = "\(one.sub) \(one.variant ?? "")"
            let named = (rule["trialsPerVariant"] as? [String: Int]).map { $0.keys.contains(one.variant ?? "") }
            check("\(name): a variant only where the checker wants one",
                  named ?? ((one.loggedVariant != nil) == (one.sub == support?["sub"] as? String)))
            let target = SimulatedTarget()
            target.acceptsFirstMouse = one.shape.acceptsFirstMouse
            let state = target.state()
            check("\(name): the preconditions of the checker",
                  Set(FocusGate.preconditions(state, pid: 1, serverHasAInFront: true).keys) == Set(rule["preconditions"] as? [String] ?? []))
            let outcome = await one.perform(
                FocusTrial(stage: target, hands: target, before: state, spot: target.spot, server: target, miss: nil))
            let metrics = rule["metrics"] as? [String: [String: Any]] ?? [:]
            let needed = Set(metrics.filter { $0.value["bounds"] != nil }.keys)
                .union((rule["passRequires"] as? [String: Any] ?? [:]).keys)
            let written = Set(outcome.metrics.keys).union(outcome.notMeasured.keys)
            check("\(name): the metrics of the checker", !metrics.isEmpty && written.isSubset(of: metrics.keys) && needed.isSubset(of: written))
        }

        let screen = Display(id: 7, bounds: CGRect(x: 0, y: 0, width: 1800, height: 1169), scale: 2, hz: 120, isMain: true)
        let logged = Display.detail([screen])["displays"] as? [[String: Any]]
        var shown = [screen]
        if let log = GateLog(gate: "self-test", settings: [:], planned: 3, displays: { shown }) {
            func runTrial(_ during: () -> Void = {}) -> Bool {
                let trial = log.start(sub: "displays", preconditions: [:])
                during()
                return trial.end(pass: true, metrics: [:])
            }
            check("a trial with the same displays counts", runTrial() && !log.displaysChanged)
            check("a trial during which the displays changed does not", !runTrial { shown = [] })
            check("the next one counts, and the run knows of the change", runTrial() && log.displaysChanged)
            log.finish()
        }
        check("a log shows size, scale, rate and which display is main, and nothing else",
              logged.map { $0.map { Set($0.keys) } } == [["width", "height", "scale", "hz", "main"]])

        let calm = ProbeEvent(index: 0, fields: ["active": true, "frontmostPid": 1, "key": "A", "order": ["A", "B", "C"]])
        func lastLook(_ state: ProbeEvent, _ events: [[String: Any]] = [], inFront: Bool = true) -> Bool {
            let seen = events.enumerated().map { ProbeEvent(index: $0.offset, fields: $0.element) }
            return !FocusGate.lastLook(state, seen[...], pid: 1, serverHasAInFront: inFront).values.contains(false)
        }
        let lost: [String: Any] = ["ev": "key", "win": "A", "isKey": false], back: [String: Any] = ["ev": "key", "win": "A", "isKey": true]
        check("a quiet end after the last trial", lastLook(calm))
        check("a focus lost after the last trial fails, also when it came back", !lastLook(calm, [lost, back]))
        check("an app that lost the front after the last trial fails", !lastLook(calm, [["ev": "active", "isActive": false]]))
        check("an order that changed after the last trial fails", !lastLook(calm, inFront: false))
        Run.say("focus-gate self-test: \(count - failed) of \(count) checks passed")
        return failed == 0 ? ExitCode.ok : ExitCode.failure
    }

    private static func checkServerOrder(_ check: (String, Bool) -> Void) {
        func order(_ readings: [(Double, [Int])]) -> ServerOrder {
            readings.reduce(into: ServerOrder()) { $0.add($1.1, from: $1.0, to: $1.0 + 0.001) }
        }
        let names = [5: "A", 6: "B", 7: "C"]
        let raised = order([(1, [9, 5, 6, 7]), (1.01, [9, 5, 6, 7]), (1.02, [9, 6, 5, 7]), (1.03, [9, 6, 5, 7]), (1.04, [9, 5, 6, 7])])
        let time = raised.msInFront(6, of: 5)
        check("the changes of the window server", raised.story(names, since: 1).map(\.order) == ["ABC", "BAC", "ABC"])
        check("how long B was in front, as seen and at most", abs(time.seen - 9) < 0.01 && abs(time.atMost - 31) < 0.01)
        check("the longest gap between two readings", abs(raised.longestGapMs - 10) < 0.01 && raised.reads == 5)
        var settled = order([(1, [9, 5, 6]), (1.01, [9, 5, 6])])
        settled.settle()
        settled.add([6, 9, 5], from: 1.05, to: 1.051)
        check("a gap after the click is kept apart", abs(settled.longestGapMs - 10) < 0.01 && abs(settled.lateGapMs - 40) < 0.01)
        check("a pass has its time", settled.passes(by: [5, 6]).count == 1 && settled.passes(by: [5, 6]).firstAt == 1.051)
        check("an order inside the target passes nothing", raised.passed(by: [5, 6, 7]) == 0)
        check("a window of the target that passes another application, only for a moment",
              order([(1, [9, 5, 6]), (2, [6, 9, 5]), (3, [9, 5, 6])]).passed(by: [5, 6]) == 1)
        check("two windows that pass count twice", order([(1, [9, 5, 6]), (2, [5, 6, 9])]).passed(by: [5, 6]) == 2)
        check("another application that comes forward or closes is no pass",
              order([(1, [9, 5, 6, 8]), (2, [8, 9, 5, 6]), (3, [8, 5, 6])]).passed(by: [5, 6]) == 0)
        check("B in front from the first reading to the last", order([(1, [6, 5]), (2, [6, 5])]).msInFront(6, of: 5).seen > 990)
    }

    private static let aim = FocusSpot(
        window: 77, global: CGPoint(x: 600, y: 500), local: CGPoint(x: 210, y: 57), fromTop: CGPoint(x: 210, y: 320))

    /// What the public fields of an event that is never posted say.
    private static func traits(_ type: CGEventType, _ shape: FocusShape) -> [String] {
        guard let event = LiveFocusHands.event(type, shape, aim, tag: 4242) else { return [] }
        let fields: [CGEventField] = [
            .mouseEventNumber, .mouseEventClickState, .mouseEventButtonNumber, .mouseEventDeltaX, .mouseEventDeltaY,
            .mouseEventSubtype, .mouseEventWindowUnderMousePointer, .mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
            .eventSourceUserData, .eventSourceUnixProcessID, .eventTargetUnixProcessID,
        ]
        let state = event.getIntegerValueField(.eventSourceStateID)  // a private source has a new number each time
        return fields.map { "\(event.getIntegerValueField($0))" } + [
            state == 0 ? "session" : state == 1 ? "hid" : "private", "\(event.timestamp == 0)", "\(event.flags.rawValue)",
            "\(event.getDoubleValueField(.mouseEventPressure))", "\(event.location)",
            "\(NSEvent(cgEvent: event)?.windowNumber ?? -1)",
        ]
    }

    private static func factors(_ a: FocusShape, _ b: FocusShape) -> Int {
        [a.acquire != b.acquire, a.acceptsFirstMouse != b.acceptsFirstMouse, a.clickState != b.clickState,
         a.address != b.address, a.timestamped != b.timestamped, a.source != b.source, a.holdMs != b.holdMs, a.movedFirst != b.movedFirst,
         a.exposed != b.exposed, a.command != b.command].filter { $0 }.count
    }
}

/// Three windows as in ProbeTarget. A wait that finds nothing moves the clock on by its timeout.
@MainActor
final class SimulatedTarget: FocusStage, FocusHands, ServerWatch {
    let spot = FocusSpot(window: 6, global: CGPoint(x: 336, y: 285), local: CGPoint(x: 176, y: 55), fromTop: CGPoint(x: 176, y: 245))
    /// Window B with its canvas and its button; `spot` lies in that canvas.
    static let layout = ProbeEvent(index: 0, fields: ["windows": ["B": [
        "number": 6, "frame": ["x": 160.0, "y": 40.0, "w": 420.0, "h": 300.0],
        "canvas": ["x": 172.0, "y": 240.0, "w": 396.0, "h": 88.0], "button": ["x": 172.0, "y": 160.0, "w": 60.0, "h": 24.0],
    ] as [String: Any]]])
    private var aim: FocusSpot?
    private var shape = FocusShape()
    var acceptsFirstMouse = false
    var stallMs = 0
    var restoreWorks = true
    var doubles = false
    var clickRaisesB = false
    var restoreKeepsOrder = false
    var restoreSelects = false
    var restoreMovesResponder = false
    var clicksLandInA = false
    var offset = 0.0
    var delaysClicks = false
    var dropsClicks = false
    var losesWindow = false
    var losesRelease = false
    var answersState = true
    var accessibilityFails = false
    var pointerTakesKey = false
    var commandStaysInB = false
    var pressTakesKey = false
    var clickActivates = false
    var clickPassesOther = false
    /// Seconds after the click at which ProbeTarget comes to the front, B passes the other application for a
    /// moment, or a third application comes to the front.
    var activatesLate: Double?
    var passesLate: Double?
    var losesFrontLate: Double?
    /// The same, but it gives the front back after 50 ms.
    var lendsFrontLate: Double?
    /// Seconds after which a click arrives.
    var clicksArriveAfter: Double?
    var listIsBlind = false
    var serverIsSilent = false
    /// The window server shows B in front all the time.
    var serverStaysBehind = false
    var mainStays = false
    /// Another application is in front, with a window over B.
    var isBehindOther = false
    var active = true
    private(set) var key = "A"
    private(set) var order = ["A", "B", "C"] { didSet { readServer() } }
    private var main = "A"
    private var served = ServerOrder()
    private var isWatched = false
    private static let numbers = ["A": 5, "B": 6, "C": 7]
    private var selection = [2, 3]
    private var responder = "textView"
    private var log: [ProbeEvent] = []
    private var delayed: [() -> Void] = []
    private var due: [(at: Double, happens: () -> Void)] = []
    private var isThirdInFront = false
    private(set) var now = 1000.0

    private var listed: [String] { listIsBlind ? ["A", "B", "C"] : order }

    func start() {
        served = ServerOrder()
        isWatched = true
        readServer()
    }

    func stop(settle: Double) async -> ServerOrder {
        readServer()
        isWatched = false
        return serverIsSilent ? ServerOrder() : served
    }

    func look(settle: Double) async -> ServerOrder {
        pass(settle)
        readServer()
        defer { served.settle() }
        return serverIsSilent ? ServerOrder() : served
    }

    private func readServer(passing: Bool = false) {
        guard isWatched else { return }
        let mine = (serverStaysBehind ? ["B", "A", "C"] : order).compactMap { Self.numbers[$0] }, other = isBehindOther ? [100] : []
        served.add(passing ? [6] + other + mine.filter { $0 != 6 } : other + mine, from: now, to: now)
    }

    func mainWindow() async -> String? { main }

    var mark: Int { log.count }
    func events(since mark: Int) -> ArraySlice<ProbeEvent> { log[min(mark, log.count)...] }

    func waitFor(from: Int, timeout: Double, _ predicate: @escaping (ProbeEvent) -> Bool) async -> ProbeEvent? {
        if let found = events(since: from).first(where: predicate) { return found }
        pass(timeout)
        if timeout >= 1 {  // a delayed click arrives while the trial waits for it
            let due = delayed
            delayed = []
            due.forEach { $0() }
        }
        return events(since: from).first(where: predicate)
    }

    /// Lets time pass, and whatever is due in it happen.
    private func pass(_ seconds: Double) {
        let end = now + seconds
        while let next = due.min(by: { $0.at < $1.at }), next.at <= end {
            due.removeAll { $0.at == next.at }
            now = max(now, next.at)
            next.happens()
        }
        now = end
    }

    func request(_ command: [String: Any], timeout: Double) async -> ProbeEvent? {
        if command["cmd"] as? String == "focus" {
            order = ["A"] + order.filter { $0 != "A" }
            makeKey("A")
            return emit("reply", ["ok": true])
        }
        return answersState ? state() : nil
    }

    func state() -> ProbeEvent {
        emit("reply", [
            "active": active, "frontmostPid": active ? 1 : isThirdInFront ? 3 : Int(getpid()), "key": key, "order": listed, "windowNumbers": Self.numbers, "selection": ["A": selection], "firstResponder": ["A": responder],
        ])
    }

    func click(_ shape: FocusShape, at spot: FocusSpot) async -> Bool {
        if dropsClicks { return true }
        aim = spot
        self.shape = shape
        let namesWindow = shape.address == .window && !losesWindow
        if let clicksArriveAfter {
            due.append((now + clicksArriveAfter, { [self] in land(namesWindow) }))
        } else if delaysClicks { delayed.append { self.land(namesWindow) } } else { land(namesWindow) }
        return true
    }

    func scroll(at spot: FocusSpot, namesWindow: Bool) -> Bool {
        if namesWindow { return point("scrollWheel") }
        mouse("scrollWheel", "none", "app")
        return true
    }
    func hover(at spot: FocusSpot) -> Bool { point("mouseMoved") }

    func ax(_ step: FocusAX) async -> Int32 {
        if accessibilityFails { return -25204 }
        switch step {
        case .main("B") where !active: if !mainStays { main = "B" }
        case .main("B"), .focusedWindow("B"): makeKey("B")
        case .pressCommandButton, .pressToolbarItem, .pressCheckBox:
            emit("command", ["win": commandStaysInB ? "B" : active ? key : main])
            if pressTakesKey { makeKey("B") }
        default:
            guard restoreWorks else { break }
            now += 0.016
            if !restoreKeepsOrder { order = ["A", "B", "C"] }
            if restoreSelects { selection = [0, 0] }
            if restoreMovesResponder {
                responder = "window"
                emit("firstResponder", ["win": "A", "role": responder])
            }
            makeKey("A")
        }
        return 0
    }

    private func point(_ type: String) -> Bool {
        if pointerTakesKey { makeKey("B") }
        for at in ["app", "canvas"] { mouse(type, "B", at) }
        return true
    }

    private func land(_ namesWindow: Bool) {
        now += 0.005
        let button = shape.rightButton ? "rightMouse" : "leftMouse", down = button + "Down", up = button + "Up"
        if !namesWindow { return [down, up].forEach { mouse($0, "none", "app") } }
        let window = clicksLandInA ? "A" : "B"
        mouse(down, window, "app")
        let delivers = (key == window || acceptsFirstMouse) && offset < 188  // half the width of the canvas
        if clickActivates {
            active = true
            emit("active", ["isActive": true])
        }
        if clickRaisesB { order = ["B", "A", "C"] }
        if clickPassesOther {
            readServer(passing: true)
            now += 0.016
            readServer()
        }
        if let activatesLate {
            due.append((now + activatesLate, { [self] in
                active = true
                emit("active", ["isActive": true])
            }))
        }
        if let passesLate {
            due.append((now + passesLate, { [self] in readServer(passing: true) }))
            due.append((now + passesLate + 0.016, { [self] in readServer() }))
        }
        if let lendsFrontLate {
            due.append((now + lendsFrontLate, { [self] in
                isThirdInFront = true
                emit("otherActivation", ["pid": 3])
            }))
            due.append((now + lendsFrontLate + 0.05, { [self] in
                isThirdInFront = false
                emit("otherActivation", ["pid": Int(getpid())])
            }))
        }
        if let losesFrontLate { due.append((now + losesFrontLate, { [self] in isThirdInFront = true })) }
        if active { makeKey(window) } else if !mainStays { main = window }
        if let aim, aim == (try? FocusSpot.find(.button, in: Self.layout)) {
            guard acceptsFirstMouse else { return }
            for _ in 0..<(doubles ? 2 : 1) { emit("action", ["win": window, "control": "button"]) }
            return
        }
        if delivers { mouse(down, window, "canvas") }
        mouse(up, window, "app")
        if delivers && !losesRelease { mouse(up, window, "canvas") }
        if delivers && doubles { for type in [down, up] { mouse(type, window, "canvas") } }
    }

    private func makeKey(_ window: String) {
        guard key != window else { return }
        emit("key", ["win": key, "isKey": false, "order": listed])
        key = window
        emit("key", ["win": window, "isKey": true, "order": listed])
        now += Double(stallMs) / 1000
    }

    private func mouse(_ type: String, _ window: String, _ at: String) {
        emit("event", ["type": type, "win": window, "at": at, "tagged": true, "clickCount": shape.clickState, "x": (aim ?? spot).local.x + offset, "y": Double((aim ?? spot).local.y)])
    }

    @discardableResult
    private func emit(_ kind: String, _ fields: [String: Any]) -> ProbeEvent {
        let event = ProbeEvent(index: log.count, fields: fields.merging(["ev": kind, "t": now]) { $1 })
        log.append(event)
        return event
    }
}
