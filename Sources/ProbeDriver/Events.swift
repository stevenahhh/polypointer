import AppKit
import AXDriver
@_spi(EventCase) import EventDriver
import GuardKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine
import SystemKit

/// The driver for events under the real engine, before the product may use it. This process gives the verdict that
/// turns it on by an initializer; the app has no such way, and a test looks for one in its built files.
///   events --other-app N   N clicks (default 40) into window B of ProbeTarget while ProbeDriver is in front with a
///                          window over it: near the four corners of the canvas three times each, and on a button. The
///                          first click that breaks a bound ends the run
///   events --same-app N    N clicks (default 200) while the person uses ProbeTarget: each refused because no driver
///                          offers it there, which is the only reason that counts, and no event arrives
///   events --cover-check   5 clicks into window B with nothing over it, then 5 with a window of ProbeDriver over it. A
///                          click that is refused does not end it, one that disturbs does. `CoverResult` has the rule
///   events --self-check    the bounds against a simulated target; no screen, no permission
/// All but the last need `gui-run --log-dir DIR` and the installed Polypointer.app, whose watchdog they use.
///
/// Bounds, fixed on 2026-12-25 before any run: each click delivered exactly once, its release arrived in the same
/// window, the receipt says done, no activation, the front not lost, no window of the target in front of one of
/// another application, and no pause of the driver.
enum Events {
    enum Mode: Equatable { case otherApp(Int), sameApp(Int), coverCheck }

    static func parse(_ arguments: [String]) -> Mode? {
        guard let name = arguments.first, arguments.count <= 2 else { return nil }
        func count(or standard: Int) -> Int? {
            guard arguments.count == 2 else { return standard }
            return Int(arguments[1]).flatMap { (1...200).contains($0) ? $0 : nil }
        }
        switch name {
        case "--other-app": return count(or: 2 * Turn.cycle.count).map(Mode.otherApp)
        case "--same-app": return count(or: 200).map(Mode.sameApp)
        case "--cover-check": return arguments.count == 1 ? .coverCheck : nil
        default: return nil
        }
    }

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        if arguments == ["--self-check"] { return await EventsCheck.run() }
        guard let mode = parse(arguments) else {
            Run.say("usage: events --other-app N | --same-app N | --cover-check | --self-check, with N from 1 to 200")
            return ExitCode.usage
        }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }
        let (name, planned) = switch mode {
        case .otherApp(let count): ("otherApp", count)
        case .sameApp: ("sameApp", 1)
        case .coverCheck: ("coverCheck", 2 * CoverResult.clicks)
        }
        guard let log = GateLog(gate: "events", settings: ["case": name], planned: planned) else { return ExitCode.failure }
        Guard.noteInstalled(log)
        let rig: FocusRig
        switch await FocusRig.start(log) {
        case .over(let code): return code
        case .ready(let ready): rig = ready
        }
        do {
            let agent = try await Agent(rig)
            let code = switch mode {
            case .otherApp(let count): try await clickBehind(count, rig, agent, log)
            case .sameApp(let count): try await refused(count, rig, agent, log)
            case .coverCheck: try await coverCheck(rig, agent, log)
            }
            await agent.leave()
            return code
        } catch {
            return FocusRig.stop(error, log)
        }
    }

    // MARK: Another application is in front

    /// What a click is about. The first one finds A as the main window of the target; the others find B, as the click
    /// before left it. Nothing is set back in between.
    struct Turn: Equatable {
        enum Place: String, CaseIterable { case topLeft, topRight, bottomLeft, bottomRight, button }

        let name: String
        let place: Place

        var isFirst: Bool { name == "first" }
        var variant: String { place == .button ? "\(name) button" : "\(name) \(place.rawValue)" }

        static let cycle: [Turn] = Place.allCases.filter { $0 != .button }.flatMap { corner in
            [Turn(name: "first", place: corner), Turn(name: "second", place: corner), Turn(name: "third", place: corner),
             Turn(name: "next", place: .button), Turn(name: "again", place: .button)]
        }
    }

    /// Moves A over C, so that no window of the target covers B: the driver never clicks through one. Returns where A is.
    @MainActor
    private static func uncoverB(_ rig: FocusRig) async throws -> CGRect {
        let session = rig.session
        let layout = try await FocusRig.answer(["cmd": "layout"], session)
        guard let windows = layout.fields["windows"] as? [String: [String: Any]], let a = FocusSpot.rect(windows["A"]?["frame"]),
              let c = FocusSpot.rect(windows["C"]?["frame"])
        else { throw FocusMissing("layout: the frame of A or C is missing") }
        _ = try await FocusRig.answer(
            ["cmd": "frame", "win": "A", "x": Double(c.minX), "y": Double(c.minY), "w": Double(a.width), "h": Double(a.height)], session)
        _ = try await FocusRig.answer(["cmd": "countClicks", "win": "B", "on": true], session)
        _ = try await FocusRig.answer(["cmd": "set", "acceptsFirstMouse": true, "stallOnKeyChangeMs": 0], session)
        return CGRect(origin: c.origin, size: a.size)
    }

    /// What 5 clicks without and 5 with a window over the target say. Fixed on 2026-12-25 before any run.
    enum CoverResult: String {
        case both = "the driver also clicks a covered window"
        case onlyUncovered = "the driver is of NO USE for a covered window; the capability has to say so"
        case undecided = "NOT decided: stop, report"

        static let clicks = 5

        init(uncovered: Int, covered: Int, isDisturbed: Bool) {
            self = switch (isDisturbed, uncovered, covered) {
            case (false, Self.clicks, Self.clicks): .both
            case (false, Self.clicks, 0): .onlyUncovered
            default: .undecided
            }
        }

        /// A click that did this is worse than one that was refused, and nothing more is clicked.
        static func disturbs(_ metrics: [String: Double]) -> Bool {
            ["activations", "passedWindows", "frontLost", "elsewhere", "paused"].contains { metrics[$0, default: 0] > 0 }
                || metrics["deliveries", default: 0] > 1
        }
    }

    @MainActor
    private static func coverCheck(_ rig: FocusRig, _ agent: Agent, _ log: GateLog) async throws -> Int32 {
        let session = rig.session, besideB = try await uncoverB(rig), spots = try await agent.spots(in: rig)
        let corners = Turn.Place.allCases.filter { $0 != .button }
        await OverlayStage.startAppKit()
        var passed = ["uncovered": 0, "covered": 0], delivered = 0, isDisturbed = false
        phases: for (name, frame) in [("uncovered", besideB), ("covered", rig.frameOfB)] {
            let cover = CoverWindow(over: frame)
            if name == "uncovered" { await comeToFront(rig) }
            for number in 0..<CoverResult.clicks {
                let place = corners[number % corners.count], spot = spots[place]!, mark = session.mark
                try await makeMain("A", rig, cover)
                let (state, found) = try await look(rig, cover, spot, since: mark, main: "A")
                let top = OverlayPoster.windowOnTop(at: spot.global)
                let holds = found.merging(["isOnTopAsWanted": top == (name == "covered" ? cover.number : spot.window)]) { $1 }
                if log.displaysChanged { return FocusRig.stopForDisplays() }
                guard !holds.values.contains(false) else {
                    log.skip(sub: name, preconditions: holds, variant: place.rawValue)
                    Run.say("events: stopped, \(name): \(holds.filter { !$0.value }.keys.sorted().joined(separator: ", "))")
                    isDisturbed = true
                    break phases
                }
                let trial = log.start(sub: name, preconditions: holds, variant: place.rawValue)
                let outcome = await FocusTrial(
                    stage: session, hands: rig.hands, before: state, spot: spot, server: rig.server, miss: { trial.fail($0) }
                ).clickThroughEngine(onButton: false) { await agent.click(at: spot, expecting: "Clicks: \(delivered + 1)") }
                let counts = trial.end(
                    pass: outcome.pass, metrics: outcome.metrics, notMeasured: outcome.notMeasured, detail: outcome.detail)
                if outcome.metrics["deliveries", default: 0] > 0 { delivered += 1 }
                if outcome.pass, counts { passed[name]! += 1 }
                let end = outcome.detail["endedAt"] as? String ?? "?"
                Run.say("events: \(name) \(place.rawValue): \(outcome.pass ? "passed" : "not passed, ended at \(end)")")
                if CoverResult.disturbs(outcome.metrics) {
                    isDisturbed = true
                    break phases
                }
            }
        }
        let (uncovered, covered) = (passed["uncovered"]!, passed["covered"]!)
        let result = CoverResult(uncovered: uncovered, covered: covered, isDisturbed: isDisturbed)
        log.finish(detail: ["uncovered": uncovered, "covered": covered, "result": result.rawValue])
        Run.say("events: uncovered \(uncovered)/\(CoverResult.clicks), covered \(covered)/\(CoverResult.clicks). RESULT: \(result.rawValue)")
        return result == .undecided ? ExitCode.failure : ExitCode.ok
    }

    /// The target gives the front to ProbeDriver.
    @MainActor
    static func comeToFront(_ rig: FocusRig) async {
        let mark = rig.session.mark
        _ = await rig.session.request(["cmd": "yield", "pid": Int(getpid())])
        _ = await rig.session.waitFor(from: mark, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == false }
    }

    @MainActor
    private static func clickBehind(_ count: Int, _ rig: FocusRig, _ agent: Agent, _ log: GateLog) async throws -> Int32 {
        let session = rig.session
        _ = try await uncoverB(rig)
        let spots = try await agent.spots(in: rig)

        await OverlayStage.startAppKit()
        let cover = CoverWindow(over: rig.frameOfB)
        await comeToFront(rig)
        try await makeMain("A", rig, cover)

        var passed = 0, blurred = 0, canvasClicks = 0, presses = 0, mark = session.mark
        for number in 0..<count {
            let turn = Turn.cycle[number % Turn.cycle.count], spot = spots[turn.place]!
            // Looked at before anything is set back: whatever the click before did late shows here.
            var (state, holds) = try await look(rig, cover, spot, since: mark, main: !turn.isFirst ? "B" : number == 0 ? "A" : nil)
            if turn.isFirst, number > 0, !holds.values.contains(false) {
                try await makeMain("A", rig, cover)
                (state, holds) = try await look(rig, cover, spot, since: mark, main: "A")
            }
            if log.displaysChanged { return FocusRig.stopForDisplays() }
            guard !holds.values.contains(false) else {
                log.skip(sub: "click", preconditions: holds, variant: turn.variant)
                Run.say("events: stopped before click \(number + 1): \(holds.filter { !$0.value }.keys.sorted().joined(separator: ", "))")
                break
            }
            let isButton = turn.place == .button
            if isButton { presses += 1 } else { canvasClicks += 1 }
            let expected = isButton ? "Presses: \(presses)" : "Clicks: \(canvasClicks)"
            mark = session.mark
            let trial = log.start(sub: "click", preconditions: holds, variant: turn.variant)
            let outcome = await FocusTrial(
                stage: session, hands: rig.hands, before: state, spot: spot, server: rig.server, miss: { trial.fail($0) }
            ).clickThroughEngine(onButton: isButton) { await agent.click(at: spot, expecting: expected) }
            let counts = trial.end(
                pass: outcome.pass, metrics: outcome.metrics, notMeasured: outcome.notMeasured, detail: outcome.detail)
            guard outcome.pass, counts else {
                Run.say("events: click \(number + 1) (\(turn.variant)) broke a bound; the log has it")
                break
            }
            passed += 1
            if outcome.metrics["longestGapMs", default: 0] > OtherAppGate.longestGapThatCounts { blurred += 1 }
        }
        if passed == count { await surveyReturn(rig, log) }
        log.finish(detail: ["passed": passed, "setAside": blurred])
        Run.say("events: \(passed)/\(count) passed, \(blurred) of them with a gap that does not count")
        return passed == count ? ExitCode.ok : ExitCode.failure
    }

    /// The preconditions of the other cases, and that the window is one of this run and still there.
    @MainActor
    static func look(
        _ rig: FocusRig, _ cover: CoverWindow, _ spot: FocusSpot, since mark: Int, main: String?
    ) async throws -> (state: ProbeEvent, holds: [String: Bool]) {
        let session = rig.session
        let state = try await FocusRig.answer(["cmd": "state"], session)
        let cameForward = session.events(since: mark).contains { $0.kind == "active" && $0.bool("isActive") == true }
        var holds = OtherAppGate.preconditions(
            state, windows: LiveServerWatch.windows(), target: session.pid, cover: cover.number, b: spot.window, cameForward: cameForward)
        holds["isWindowOfThisRun"] = !session.exited
            && OverlayPoster.frame(of: spot.window, owner: session.pid)?.contains(spot.global) == true
        if let main { holds["mainIs\(main)"] = await rig.hands.mainWindow() == main }
        return (state, holds)
    }

    @MainActor
    static func makeMain(_ window: String, _ rig: FocusRig, _ cover: CoverWindow) async throws {
        _ = await rig.hands.ax(.main(window))
        cover.bringForward()
        let isReady = await OverlayStage.wait(1) {
            guard NSApplication.shared.isActive,
                  ServerOrder.isInFront(cover.number, of: rig.spots.covered.window, in: LiveServerWatch.windows())
            else { return false }
            return await rig.hands.mainWindow() == window
        }
        if !isReady { throw FocusMissing("ProbeDriver did not come to the front, or \(window) did not become the main window") }
    }

    /// Where the first key would go when the person returns to the application. A was the key window before the
    /// clicks. No key is posted, and nothing of this counts.
    @MainActor
    private static func surveyReturn(_ rig: FocusRig, _ log: GateLog) async {
        let mark = rig.session.mark
        let asked = NSRunningApplication(processIdentifier: rig.session.pid)?.activate(from: .current, options: []) ?? false
        let returned = await rig.session.waitFor(from: mark, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == true }
        let state = await rig.session.request(["cmd": "state"])
        let key = returned == nil ? "not known, the target did not come to the front" : state?.string("key") ?? "none"
        log.note("survey", detail: ["keyWindowBeforeTheClicks": "A", "clicked": "B", "keyWindowOnReturn": key, "asked": asked])
        Run.say("events: survey, the key window on return is \(key)")
    }

    // MARK: The person uses the application

    @MainActor
    private static func refused(_ count: Int, _ rig: FocusRig, _ agent: Agent, _ log: GateLog) async throws -> Int32 {
        let session = rig.session, a = WindowRef(pid: session.pid, windowID: UInt32(rig.numberOfA))
        // Otherwise accessibility does not see the canvas, and the look refuses before the drivers are asked.
        _ = try await FocusRig.answer(["cmd": "countClicks", "win": "B", "on": true], session)
        guard await agent.services.personIsIn(a) else { throw FocusMissing("window A of ProbeTarget is not seen as the key window") }
        let trial = log.start(sub: "refusals", preconditions: ["personIsInA": true])
        let mark = session.mark
        var answers: [Answer] = []
        for _ in 0..<count { answers.append(await agent.click(at: rig.spots.exposed, expecting: nil)) }
        let state = await session.request(["cmd": "state"])
        let found = judge(answers, of: count, session.events(since: mark), key: state?.string("key"))
        if !found.passes { trial.fail(found.metrics) }
        trial.end(pass: found.passes, metrics: found.metrics, detail: ["endings": found.endings])
        log.finish()
        Run.say("events: \(Int(found.metrics["notOffered"]!))/\(count) not offered in the application the person uses, "
            + "\(Int(found.metrics["arrived"]!)) events arrived")
        if !found.passes { Run.say("events: the clicks ended as \(found.endings)") }
        return found.passes ? ExitCode.ok : ExitCode.failure
    }

    /// Accessibility can only read the canvas, so a click on it is refused with `noBackend` if and only if the driver for
    /// events does not offer it. Any other reason would leave open what that driver does.
    static func judge(
        _ answers: [Answer], of count: Int, _ events: ArraySlice<ProbeEvent>, key: String?
    ) -> (passes: Bool, metrics: [String: Double], endings: [String: Int]) {
        let notOffered = answers.count { $0.refusal == .noBackend }
        let metrics: [String: Double] = [
            "notOffered": Double(notOffered), "arrived": Double(events.count { $0.kind == "event" && $0.bool("tagged") == true }),
            "keyChanges": Double(events.count { $0.kind == "key" || $0.kind == "active" }),
        ]
        let endings = Dictionary(answers.map { ($0.refusal.map { "\($0)" } ?? $0.receipt, 1) }, uniquingKeysWith: +)
        return (notOffered == count && metrics["arrived"] == 0 && metrics["keyChanges"] == 0 && key == "A", metrics, endings)
    }

    // MARK: The agent

    /// What one click through the engine came back with.
    struct Answer {
        var isDone = false
        var refusal: Refusal?
        /// The receipt says that nothing of the person was changed.
        var isClean = false
        var isByEvents = false
        /// The driver sends no more events to the application.
        var isPaused = false
        var receipt = ""
        /// The checks it reached, with the time since it began. It ended at the last one.
        var trail: [EventTrail.Step] = []

        var endedAt: String { trail.last.map(\.name) ?? "before the driver looked" }
        var steps: [String] { trail.map { "\($0.name) \(String(format: "%.1f", $0.after / .milliseconds(1)))" } }
    }

    /// A seat of the real engine on `backends`, with the lease of `window`. The risk rules of the app would ask the person,
    /// and nobody answers here, so the harness approves as `Guard.SafeRisk` does.
    @MainActor
    static func openSeat(
        on window: WindowRef, backends: [any InputBackend], services: SystemServices, clock: SystemEngineClock
    ) async throws(FocusMissing) -> (host: SeatHost, seat: SeatID) {
        guard let denyList = try? LeaseDenyList.bundled() else { throw FocusMissing("the deny list cannot be read") }
        let host = SeatHost(
            backends: backends, humanFocus: services.focus, denyList: denyList, clock: clock, classifier: Guard.SafeRisk(),
            tabs: services.catalog)
        guard let seat = try? await host.engine.openSeat(),
              (try? await host.engine.lease(
                LeaseCandidate(window: window, bundleIdentifier: "local.polypointer.probe-target"), for: seat)) != nil
        else { throw FocusMissing("no seat for window B") }
        return (host, seat)
    }

    /// A seat of the real engine with the drivers of the product. It can reach window B of this run only.
    @MainActor
    private struct Agent {
        let services: SystemServices
        private let host: SeatHost
        private let seat: SeatID
        private let window: WindowRef
        private let accessibility: AccessibilityDriver
        private let events: EventDriver
        private let trail: EventTrail

        init(_ rig: FocusRig) async throws(FocusMissing) {
            let clock = SystemEngineClock(), tag = Int64(bitPattern: rig.hands.tag)
            window = WindowRef(pid: rig.session.pid, windowID: UInt32(rig.spots.covered.window))
            services = SystemServices(clock: clock)
            services.start()
            trail = EventTrail(clock: clock)
            accessibility = AccessibilityDriver(services: services, clock: clock, trail: trail)
            guard let watchdog = await Guard.startWatchdog(tag: tag, clock: clock) else {
                throw FocusMissing("the watchdog of the installed Polypointer.app does not run")
            }
            events = EventDriver(
                permission: EventPermission(clicks: true, scrolls: false), targets: OnlyThisWindow(product: AccessibilityEventTargets(driver: accessibility), window: window),
                services: services, holds: watchdog, tag: tag, clock: clock, trail: trail)
            (host, seat) = try await Events.openSeat(on: window, backends: [accessibility, events], services: services, clock: clock)
        }

        func leave() async { _ = await host.engine.closeSeat(seat) }

        /// Observes first, as an agent does, because every click changes what the window shows.
        func click(at spot: FocusSpot, expecting text: String?) async -> Answer {
            // Without an answer the click would be refused as stale, and nothing would say why.
            guard (try? await accessibility.observe(window)) != nil else { return Answer(receipt: "the window could not be observed") }
            trail.begin()
            let point = Target.point(WindowPoint(x: spot.fromTop.x, y: spot.fromTop.y))
            let receipt = await host.engine.perform(.click(point, expect: text.flatMap { Condition(.textPresent, text: $0) }), seat: seat)
            return Answer(receipt, isPaused: !events.memory.pausedApps.isEmpty, trail: trail.steps)
        }

        /// The corners of the canvas, 10 points further in, and the middle of the button "Press".
        func spots(in rig: FocusRig) async throws(FocusMissing) -> [Turn.Place: FocusSpot] {
            let reply = try await FocusRig.answer(["cmd": "canvas", "win": "B"], rig.session), frame = rig.frameOfB
            guard let canvas = FocusSpot.rect(reply.fields.filter { ["x", "y", "w", "h"].contains($0.key) }),
                  let button = (try? await accessibility.observe(window))?.elements
                    .first(where: { $0.role == "AXButton" && $0.label == "Press" })?.frame
            else { throw FocusMissing("the canvas or the button of B is not found") }
            let inner = canvas.insetBy(dx: 10, dy: 10)
            return Dictionary(uniqueKeysWithValues: Turn.Place.allCases.map { place in
                let point = switch place {
                case .topLeft: CGPoint(x: inner.minX, y: inner.minY)
                case .topRight: CGPoint(x: inner.maxX, y: inner.minY)
                case .bottomLeft: CGPoint(x: inner.minX, y: inner.maxY)
                case .bottomRight: CGPoint(x: inner.maxX, y: inner.maxY)
                case .button: CGPoint(x: frame.minX + button.midX, y: frame.minY + button.midY)
                }
                let x = point.x.rounded(), y = point.y.rounded()
                return (place, FocusSpot(
                    window: rig.spots.covered.window, global: CGPoint(x: x, y: y), local: CGPoint(x: x - frame.minX, y: frame.maxY - y),
                    fromTop: CGPoint(x: x - frame.minX, y: y - frame.minY)))
            })
        }
    }

    /// The look of the product, and directly before the event once more that the window belongs to this run.
    private struct OnlyThisWindow: EventTargets {
        let product: AccessibilityEventTargets
        let window: WindowRef

        private struct Look: EventLook {
            let look: any EventLook
            let window: WindowRef
            var identity: String { look.identity }
            var point: CGPoint { look.point }
            var texts: TextsLook { look.texts }
            var textsReadAt: Moment { look.textsReadAt }

            func again(until deadline: Moment) async throws(ActionError) -> any EventLook {
                let next = try await look.again(until: deadline)
                guard await OverlayPoster.frame(of: Int(window.windowID), owner: window.pid) != nil else { throw .notDispatched(.leaseLost) }
                return Look(look: next, window: window)
            }

            func effect(until deadline: Moment) async -> Proof { await look.effect(until: deadline) }
        }

        func look(
            at target: Target, in window: WindowRef, toClick: Bool, expect: Condition?, mustBeUnchanged: Bool, until deadline: Moment
        ) async throws(ActionError) -> any EventLook {
            guard window == self.window, toClick else { throw .notDispatched(.unsupported) }
            let look = try await product.look(
                at: target, in: window, toClick: true, expect: expect, mustBeUnchanged: mustBeUnchanged, until: deadline)
            return Look(look: look, window: window)
        }
    }
}

extension EventTrail.Step {
    /// The check, the role of what lies there and the part that differed or was unread, never a value.
    var name: String { check.rawValue + (role.map { " \($0)" } ?? "") + (part.map { " \($0.rawValue)" } ?? "") }
}

extension Events.Answer {
    /// What the receipt of the engine says.
    init(_ receipt: ActionReceipt, isPaused: Bool, trail: [EventTrail.Step]) {
        self.init(
            isClean: receipt.guardReport == .clean, isByEvents: receipt.backend == .processEvents, isPaused: isPaused,
            receipt: "\(receipt.outcome)", trail: trail)
        if case .done = receipt.outcome { isDone = true }
        if case .refused(let refusal) = receipt.outcome { self.refusal = refusal }
    }
}

extension FocusTrial {
    /// One click through the engine while another application is in front.
    func clickThroughEngine(onButton: Bool, _ click: () async -> Events.Answer) async -> FocusOutcome {
        let start = stage.mark, began = hands.now
        server?.start()
        let answer = await click()
        return await watched(from: start, began, wanted: Self.wantedOfEngine) { facts, events in
            Shown(
                metrics: Self.metrics(facts, events, onButton: onButton, answer),
                detail: ["receipt": answer.receipt, "endedAt": answer.endedAt, "checksMs": answer.steps, "fate": facts.fate.rawValue, "presses": facts.pressDetail])
        }
    }

    static let wantedOfEngine: [String: Double] = [
        "deliveries": 1, "releasesInWindow": 1, "elsewhere": 0, "done": 1, "clean": 1, "byEvents": 1, "paused": 0,
    ]

    /// AppKit takes the release of a click on a button out of the queue before anybody else sees it. The action of the
    /// button is then the delivery, and it is sent only if the release arrived over the button.
    static func metrics(_ facts: FocusFacts, _ events: ArraySlice<ProbeEvent>, onButton: Bool, _ answer: Events.Answer) -> [String: Double] {
        let actions = events.filter { $0.kind == "action" && $0.string("control") == "button" && $0.string("win") == "B" }.count
        let halves = events.filter {
            $0.kind == "event" && $0.string("at") == "app" && $0.bool("tagged") == true
                && ["leftMouseDown", "leftMouseUp"].contains($0.string("type"))
        }
        let releases = halves.filter { $0.string("type") == "leftMouseUp" && $0.string("win") == "B" }.count
        return [
            "deliveries": Double(onButton ? actions : facts.deliveries), "releasesInWindow": Double(onButton ? actions : releases),
            "elsewhere": Double(halves.filter { $0.string("win") != "B" }.count), "done": answer.isDone ? 1 : 0,
            "clean": answer.isClean ? 1 : 0, "byEvents": answer.isByEvents ? 1 : 0, "paused": answer.isPaused ? 1 : 0,
        ]
    }
}
