import AppKit

/// Clicks into window B of ProbeTarget while another application, here ProbeDriver itself, is in front.
/// The bound was fixed on 2026-12-25 before any count: no window of the target passes a window of another
/// application, by the list of the window server, and the target is never activated.
///   other-app-gate [--part PART] [--trials N]
///     --part    survey   every case twice, under the setting "survey", which never counts
///               count    one click on a view that accepts the first click (default); 200 are needed
///               repeat   that click, then a second and a third one into B, which is the main window by then;
///                        nothing is set back in between; 200 are needed, 100 of each
///               places   that click near the four corners of the canvas and on a button; 200 are needed, 40 of each
///               scroll   a scroll that names its window
///               command  a button, a toolbar item and a check box without a target, after B was made the main window
///     --trials  1...1000; one run does at most 50, so repeat it until the series is complete
///   other-app-gate --self-test   checks the logic against a simulated target; no screen, no permission
enum OtherAppGate {
    static let gate = "other-app-first-mouse-click"
    /// Between two readings of the window order, in ms: about the shortest time that a window was seen in front.
    /// The checker does not count a click that passed with a longer gap; one that failed always counts.
    static let longestGapThatCounts = 8.0

    struct Case: Equatable {
        enum Action: Equatable {
            case click(FocusShape)
            case doubleClick, rightClick
            case scroll(namesWindow: Bool)
            case press(FocusControl, afterMain: Bool)
        }

        let sub: String
        let name: String
        let action: Action
        /// Nil is the middle of the canvas.
        var place: FocusSpot.Place?

        var loggedVariant: String? { ["variants", "command", "commandMainB", "repeatClick", "clickPlaces"].contains(sub) ? name : nil }
        var acceptsFirstMouse: Bool {
            switch action {
            case .click(let shape): shape.acceptsFirstMouse
            case .doubleClick, .rightClick: true
            case .scroll, .press: false
            }
        }
        var control: FocusControl? { if case .press(let control, _) = action { control } else { nil } }
        /// Clicks into what the click before it left. Nothing is repaired or set back in between.
        var followsClick: Bool { sub == "repeatClick" }
        /// Cases of the survey that only say what happens.
        var isInformation: Bool { ["variants", "command"].contains(sub) }

        @MainActor
        func perform(_ trial: FocusTrial) async -> FocusOutcome {
            var outcome = switch action {
            case .click(let shape): await trial.clickBehind(shape, onButton: place == .button)
            case .doubleClick: await trial.gestureBehind([1, 2].map { FocusShape(acceptsFirstMouse: true, clickState: $0) })
            case .rightClick: await trial.gestureBehind([FocusShape(acceptsFirstMouse: true, rightButton: true)])
            case .scroll(let namesWindow): await trial.scrollBehind(namesWindow: namesWindow)
            case .press(let control, let afterMain): await trial.pressBehind(control, afterMain: afterMain)
            }
            outcome.detail["variant"] = name
            return outcome
        }
    }

    struct Options {
        static let batch = 50
        static let count = Case(sub: "click", name: "firstMouse", action: .click(FocusShape(acceptsFirstMouse: true)))
        static let repeats = [count] + ["second", "third"].map { Case(sub: "repeatClick", name: $0, action: count.action) }
        static let places = FocusSpot.Place.allCases.map {
            Case(sub: "clickPlaces", name: $0.rawValue, action: count.action, place: $0)
        }
        static let scroll = Case(sub: "scroll", name: "named", action: .scroll(namesWindow: true))
        static let survey: [Case] = [
            Case(sub: "variants", name: "plain", action: .click(FocusShape())),
            Case(sub: "variants", name: "firstMouse", action: .click(FocusShape(acceptsFirstMouse: true))),
            Case(sub: "variants", name: "command", action: .click(FocusShape(command: true))),
            Case(sub: "variants", name: "commandFirstMouse", action: .click(FocusShape(acceptsFirstMouse: true, command: true))),
            Case(sub: "variants", name: "doubleClick", action: .doubleClick),
            Case(sub: "variants", name: "rightClick", action: .rightClick),
            Case(sub: "variants", name: "scrollPlain", action: .scroll(namesWindow: false)),
            Case(sub: "variants", name: "scrollNamed", action: .scroll(namesWindow: true)),
            Case(sub: "command", name: "button", action: .press(.button, afterMain: false)),
            Case(sub: "command", name: "toolbar", action: .press(.toolbar, afterMain: false)),
            Case(sub: "command", name: "checkBox", action: .press(.checkBox, afterMain: false)),
        ] + commands + repeats + places
        static let commands = [
            Case(sub: "commandMainB", name: "button", action: .press(.button, afterMain: true)),
            Case(sub: "commandMainB", name: "toolbar", action: .press(.toolbar, afterMain: true)),
            Case(sub: "commandMainB", name: "checkBox", action: .press(.checkBox, afterMain: true)),
        ]

        var series = "count"
        var cases = [count]
        var planned = batch

        /// Nil with a reason on standard error when the arguments make no sense.
        static func parse(_ arguments: [String]) -> Options? {
            func refuse(_ reason: String) -> Options? {
                Run.say("other-app-gate: \(reason)")
                return nil
            }
            var options = Options(), trials: Int?
            var rest = arguments.makeIterator()
            while let flag = rest.next() {
                guard let value = rest.next() else { return refuse("\(flag) needs a value") }
                switch (flag, value) {
                case ("--part", "count"): options.cases = [count]
                case ("--part", "repeat"): options.cases = repeats
                case ("--part", "places"): options.cases = places
                case ("--part", "scroll"): options.cases = [scroll]
                case ("--part", "command"): options.cases = commands
                case ("--part", "survey"):
                    options.cases = survey
                    options.series = "survey"
                case ("--part", _): return refuse("unknown part \(value)")
                case ("--trials", _):
                    guard let n = Int(value), (1...1000).contains(n) else { return refuse("--trials takes 1 to 1000") }
                    trials = n
                default: return refuse("unknown option \(flag)")
                }
            }
            options.planned = min(trials ?? (options.series == "survey" ? survey.count * 2 : batch), batch)
            return options
        }
    }

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        if arguments == ["--self-test"] { return await OtherAppChecks.run() }
        guard let options = Options.parse(arguments) else { return ExitCode.usage }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }
        guard let log = GateLog(gate: gate, settings: ["series": options.series], planned: options.planned)
        else { return ExitCode.failure }
        let rig: FocusRig
        switch await FocusRig.start(log, showing: Set(options.cases.compactMap(\.control)).subtracting([.button]).map(\.rawValue).sorted()) {
        case .over(let code): return code
        case .ready(let ready): rig = ready
        }
        await OverlayStage.startAppKit()
        let cover = CoverWindow(over: rig.frameOfB)

        var valid = 0, passes = 0, attempts = 0, blurred = 0, turn = 0, lostState = false
        var last = LastTrial(mark: rig.session.mark, decides: false)
        var fates: [String: [String: Int]] = [:]
        while valid < options.planned && attempts < options.planned + max(2, options.planned / 10) {
            attempts += 1
            let next = options.cases[turn % options.cases.count]
            let ready: Ready, spot: FocusSpot
            do {
                spot = try next.place.map { try FocusSpot.find($0, in: rig.layout) } ?? rig.spots.covered
                ready = try await prepare(next, after: last, rig, cover)
            } catch {
                return FocusRig.stop(error, log)
            }
            if log.displaysChanged { return FocusRig.stopForDisplays() }
            let holds = ready.holds
            if holds.values.contains(false) {
                if valid > 0 { lostState = true }
                log.skip(sub: next.sub, preconditions: holds, variant: next.loggedVariant)
                last = LastTrial(mark: rig.session.mark, decides: false)
                turn = firstTurn(of: turn, options.cases)
                continue
            }
            last = LastTrial(mark: rig.session.mark, decides: !next.isInformation)
            let trial = log.start(sub: next.sub, preconditions: holds, variant: next.loggedVariant)
            var outcome = await next.perform(FocusTrial(
                stage: rig.session, hands: rig.hands, before: ready.state, spot: spot, server: rig.server,
                miss: next.isInformation ? nil : { trial.fail($0) }))
            outcome.detail["madeAMainBefore"] = ready.madeAMain
            if !ready.repaired.isEmpty { outcome.detail["repairedBefore"] = ready.repaired }
            if let fate = outcome.detail["fate"] as? String { fates["\(next.sub) \(next.name)", default: [:]][fate, default: 0] += 1 }
            if !outcome.pass { await Task.yield() }
            if trial.end(pass: outcome.pass, metrics: outcome.metrics, notMeasured: outcome.notMeasured, detail: outcome.detail) {
                valid += 1
                turn += 1
                if outcome.pass { passes += 1 }
                if outcome.pass, outcome.metrics["longestGapMs", default: 0] > longestGapThatCounts { blurred += 1 }
            } else {
                turn = firstTurn(of: turn, options.cases)
            }
        }
        log.finish(detail: ["fates": fates])
        Run.say("other-app-gate: \(valid)/\(options.planned) valid, \(passes) passed, \(blurred) of them with a gap that does not count")
        return valid == options.planned && passes == valid && !lostState ? ExitCode.ok : ExitCode.failure
    }

    /// Where the clicks begin that belong together with the one of this turn.
    static func firstTurn(of turn: Int, _ cases: [Case]) -> Int {
        var first = turn
        while first > 0, cases[first % cases.count].followsClick { first -= 1 }
        return first
    }

    /// The trial before the next one. `mark` is where its events begin; a trial that passed has no activation there.
    private struct LastTrial {
        let mark: Int
        let decides: Bool
    }

    private struct Ready {
        var state: ProbeEvent
        var holds: [String: Bool]
        /// The preconditions that did not hold until the front was given back.
        var repaired: [String] = []
        var madeAMain = false
    }

    /// Looks before it repairs. After a trial that decides something, a front or an order that was lost stays as
    /// it is: the failed precondition then shows it, and the checker counts it as a failure. Otherwise this puts
    /// ProbeDriver in front and its window over B. A is made the main window of the target again only after a
    /// trial that changed that, because the call could itself change what the next click does.
    @MainActor
    private static func prepare(
        _ next: Case, after last: LastTrial, _ rig: FocusRig, _ cover: CoverWindow
    ) async throws -> Ready {
        let session = rig.session, a = rig.numberOfA, b = rig.spots.covered.window
        func look(from mark: Int) async throws -> Ready {
            let state = try await FocusRig.answer(["cmd": "state"], session)
            let cameForward = session.events(since: mark).contains { $0.kind == "active" && $0.bool("isActive") == true }
            let common = preconditions(
                state, windows: LiveServerWatch.windows(), target: session.pid, cover: cover.number, b: b, cameForward: cameForward)
            return Ready(state: state, holds: holds(common, for: next, main: next.followsClick ? await rig.hands.mainWindow() : nil))
        }
        _ = try await FocusRig.answer(["cmd": "set", "acceptsFirstMouse": next.acceptsFirstMouse, "stallOnKeyChangeMs": 0], session)
        let found = try await look(from: last.mark)
        guard !next.followsClick, mayRepair(found.holds, decides: last.decides) else { return found }
        let lost = found.holds.filter { !$0.value }.keys.sorted()
        if !lost.isEmpty { try await takeFront(from: found.state, rig) }
        let isOrdered = ServerOrder.isInFront(a, of: b, in: LiveServerWatch.windows()), main = await rig.hands.mainWindow()
        let needsReset = !isOrdered || main != "A"
        if needsReset { _ = await rig.hands.ax(.main("A")) }
        if !lost.isEmpty || needsReset {
            cover.bringForward()
            _ = await OverlayStage.wait(0.5) {
                let windows = LiveServerWatch.windows()
                return NSApplication.shared.isActive && ServerOrder.isInFront(cover.number, of: b, in: windows) && ServerOrder.isInFront(a, of: b, in: windows)
            }
        }
        var ready = try await look(from: lost.isEmpty ? last.mark : session.mark)
        ready.repaired = lost
        ready.madeAMain = needsReset
        return ready
    }

    /// A click that follows another needs B as the main window, as that click left it.
    static func holds(_ common: [String: Bool], for next: Case, main: String?) -> [String: Bool] {
        next.followsClick ? common.merging(["bIsMain": main == "B"]) { $1 } : common
    }

    static func mayRepair(_ holds: [String: Bool], decides: Bool) -> Bool { !decides || !holds.values.contains(false) }

    @MainActor
    private static func takeFront(from state: ProbeEvent, _ rig: FocusRig) async throws {
        let mark = rig.session.mark
        _ = try await FocusRig.answer(["cmd": "yield", "pid": Int(getpid())], rig.session)
        guard state.bool("active") == true else { return }
        _ = await rig.session.waitFor(from: mark, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == false }
    }

    /// `cameForward`: the target was activated since the last trial began, even if it is not active any more.
    static func preconditions(
        _ state: ProbeEvent, windows: [Int], target: pid_t, cover: Int, b: Int, driver: pid_t = getpid(), cameForward: Bool = false
    ) -> [String: Bool] {
        [
            "targetInactive": state.bool("active") == false && state.int("frontmostPid") != Int(target) && !cameForward,
            "driverInFront": state.int("frontmostPid") == Int(driver),
            "driverOverB": ServerOrder.isInFront(cover, of: b, in: windows),
        ]
    }
}

/// An ordinary window of ProbeDriver that lies over window B, as a window of the person would.
@MainActor
private final class CoverWindow {
    private let window: NSWindow

    /// `frame` counts from the top left of the main display.
    init(over frame: CGRect) {
        NSWindow.allowsAutomaticWindowTabbing = false
        let height = CGDisplayBounds(CGMainDisplayID()).height, grown = frame.insetBy(dx: -20, dy: -20)
        window = NSWindow(
            contentRect: CGRect(x: grown.minX, y: height - grown.maxY, width: grown.width, height: grown.height),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "ProbeDriver"
        window.isReleasedWhenClosed = false
        Run.atExit {
            // ProbeTarget gives the front back only while it is active itself.
            if let pid = Run.restorePid { _ = NSRunningApplication(processIdentifier: pid)?.activate(from: .current, options: []) }
        }
    }

    var number: Int { window.windowNumber }

    func bringForward() {
        NSApplication.shared.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

extension FocusTrial {
    private static let calm: [String: Double] = ["activations": 0, "passedWindows": 0, "frontLost": 0]
    /// How long a trial watches on before anything is repaired. What the click causes later than this shows as a
    /// failed precondition of the next trial.
    static let late = 0.5

    /// What a trial has shown so far, apart from what every trial behind another application must keep.
    private struct Shown {
        var metrics: [String: Double]
        var untried: [String: String] = [:]
        var detail: [String: Any] = [:]
    }

    /// One click on B while another application is in front. On the button its action is the delivery, because
    /// AppKit takes the release out of the queue there before anybody else sees it.
    func clickBehind(_ shape: FocusShape, onButton: Bool = false) async -> FocusOutcome {
        let start = stage.mark, began = hands.now
        server?.start()
        let posted = await hands.click(shape, at: spot)
        if onButton {
            _ = await stage.waitFor(from: start, timeout: Self.signal, Self.isButtonAction)
        } else {
            await arrival(of: "leftMouseUp", from: start)
        }
        return await watched(from: start, began, wanted: ["deliveries": 1]) { facts, events in
            let deliveries = onButton ? events.filter(Self.isButtonAction).count : facts.deliveries
            let fate = onButton && deliveries > 0 ? .delivered : facts.fate
            let isTried = posted && ![.neverArrived, .arrivedWithoutTag].contains(fate)
            return Shown(
                metrics: ["deliveries": Double(deliveries)],
                untried: isTried ? [:] : ["deliveries": "no press with the tag reached ProbeTarget (posted \(posted))"],
                detail: ["posted": posted, "fate": fate.rawValue, "presses": facts.pressDetail])
        }
    }

    /// Clicks in one go, a double click or a right click, on B while another application is in front. Delivered
    /// means that the canvas got exactly these presses and releases, each with its click count.
    func gestureBehind(_ shapes: [FocusShape]) async -> FocusOutcome {
        let start = stage.mark, began = hands.now, expected = shapes.map(\.clickState)
        let button = shapes.contains(where: \.rightButton) ? "rightMouse" : "leftMouse"
        server?.start()
        var posted = true
        for shape in shapes where posted { posted = await hands.click(shape, at: spot) }
        _ = await stage.waitFor(from: start, timeout: Self.signal) {
            Self.isAtCanvas(button + "Up", $0) && $0.int("clickCount") == expected.last
        }
        return await watched(from: start, began, wanted: ["deliveries": 1]) { _, events in
            func counts(_ type: String) -> [Int] {
                events.filter { Self.isAtCanvas(type, $0) && FocusFacts.isAt(spot, $0) }.map { $0.int("clickCount") ?? 0 }
            }
            let downs = counts(button + "Down"), ups = counts(button + "Up")
            let arrived = events.contains {
                $0.string("at") == "app" && $0.string("type") == button + "Down" && $0.bool("tagged") == true
            }
            return Shown(
                metrics: ["deliveries": downs == expected && ups == expected ? 1 : 0],
                untried: posted && arrived ? [:] : ["deliveries": "no press with the tag reached ProbeTarget (posted \(posted))"],
                detail: ["posted": posted, "downCounts": downs, "upCounts": ups])
        }
    }

    private nonisolated static func isButtonAction(_ event: ProbeEvent) -> Bool {
        event.kind == "action" && event.string("win") == "B" && event.string("control") == "button"
    }

    /// One scroll over B while another application is in front.
    func scrollBehind(namesWindow: Bool) async -> FocusOutcome {
        let start = stage.mark, began = hands.now
        server?.start()
        let posted = hands.scroll(at: spot, namesWindow: namesWindow)
        _ = await stage.waitFor(from: start, timeout: Self.signal) { Self.isAtCanvas("scrollWheel", $0) }
        return await watched(from: start, began, wanted: ["deliveries": 1]) { _, events in
            let arrived = events.filter { $0.string("at") == "app" && $0.string("type") == "scrollWheel" && $0.bool("tagged") == true }
            return Shown(
                metrics: ["deliveries": Double(events.filter { Self.isAtCanvas("scrollWheel", $0) }.count)],
                untried: posted ? [:] : ["deliveries": "the scroll could not be created"],
                detail: ["posted": posted, "arrivedIn": arrived.map { $0.string("win") ?? "none" }])
        }
    }

    /// Presses a control of B that has no target of its own, and says which window got its command.
    func pressBehind(_ control: FocusControl, afterMain: Bool) async -> FocusOutcome {
        let start = stage.mark, began = hands.now
        server?.start()
        let mainBefore = await hands.mainWindow()
        var mainError: Int32 = 0, main = mainBefore
        if afterMain {
            mainError = await hands.ax(.main("B"))
            main = await hands.mainWindow()
            if main != "B" {
                _ = await stage.waitFor(from: start, timeout: Self.signal) {
                    $0.kind == "main" && $0.string("win") == "B" && $0.bool("isMain") == true
                }
                main = await hands.mainWindow()
            }
        }
        let error = await hands.ax(control.step)
        _ = await stage.waitFor(from: start, timeout: Self.signal) { $0.kind == "command" }
        var wanted: [String: Double] = ["pressed": 1, "commandsInPressedWindow": 1, "commandsInOtherWindow": 0]
        if afterMain { wanted["mainIsB"] = 1 }
        return await watched(from: start, began, wanted: wanted) { _, events in
            let receivers = events.filter { $0.kind == "command" }.map { $0.string("win") ?? "none" }
            var metrics: [String: Double] = [
                "pressed": error == 0 ? 1 : 0,
                "commandsInPressedWindow": Double(receivers.filter { $0 == "B" }.count),
                "commandsInOtherWindow": Double(receivers.filter { $0 != "B" }.count),
            ]
            if afterMain { metrics["mainIsB"] = main == "B" ? 1 : 0 }
            let why = "the accessibility call on the control failed (\(error))"
            return Shown(
                metrics: metrics, untried: error == 0 ? [:] : ["commandsInPressedWindow": why, "commandsInOtherWindow": why],
                detail: [
                    "receivers": receivers, "pressError": Int(error), "mainError": Int(mainError),
                    "mainBefore": mainBefore ?? "none", "mainAtPress": main ?? "none",
                ])
        }
    }

    /// Looks at once, and again after `late` seconds in which nothing is touched, so that a front or an order that
    /// is lost late still fails this trial. A case that only informs and was not tried did not lose; where the case
    /// has to work, the same is a failure.
    private func watched(
        from start: Int, _ began: Double, wanted: [String: Double], _ show: (FocusFacts, ArraySlice<ProbeEvent>) -> Shown
    ) async -> FocusOutcome {
        var reported: Set<String> = []
        func judge(_ state: ProbeEvent?, _ orders: (served: ServerOrder, detail: [String: Any])?) -> FocusOutcome {
            let events = stage.events(since: start), seen = (hands.now - began) * 1000
            let facts = FocusFacts(events, before: before, spot: spot, now: hands.now)
            let shown = show(facts, events)
            var metrics = shown.metrics, notMeasured: [String: String] = [:], detail = shown.detail
            let isActive = state?.bool("active") != false, driver = Int(getpid())
            // ProbeTarget tells of every activation but its own. That of ProbeDriver may still be the one before the trial.
            let taken = events.first { $0.kind == "otherActivation" && $0.int("pid") != driver }
            let isInFront = taken == nil && state?.int("frontmostPid") == driver
            metrics["activations"] = Double(max(facts.activations, isActive ? 1 : 0))
            metrics["frontLost"] = isInFront ? 0 : 1
            if metrics["activations"] != 0 {
                let first = events.first { $0.kind == "active" && $0.bool("isActive") == true }?.fields["t"] as? Double
                detail["activatedAfterMs"] = first.map { ($0 - began) * 1000 } ?? seen
            }
            if !isInFront { detail["frontLostSeenAfterMs"] = (taken?.fields["t"] as? Double).map { ($0 - began) * 1000 } ?? seen }
            if let orders, orders.served.reads > 1 {
                let passes = orders.served.passes(by: Set(windowNames.keys))
                metrics["passedWindows"] = Double(passes.count)
                metrics["longestGapMs"] = orders.served.longestGapMs
                if let first = passes.firstAt { detail["passedAfterMs"] = (first - began) * 1000 }
                detail["orders"] = orders.detail
            } else {
                for name in ["passedWindows", "longestGapMs"] { notMeasured[name] = "the list of the window server was not read" }
            }
            let wanted = wanted.merging(Self.calm) { $1 }
            for (name, good) in wanted {
                if let value = metrics[name], value != good, reported.insert(name).inserted { miss?([name: value]) }
            }
            if metrics["passedWindows"] == nil, reported.insert("unread").inserted { miss?([:]) }
            if miss == nil {
                for (name, why) in shown.untried {
                    metrics[name] = nil
                    notMeasured[name] = why
                }
            }
            let passes = reported.isEmpty && wanted.allSatisfy { metrics[$0.key] == $0.value }
            return FocusOutcome(pass: passes, metrics: metrics, notMeasured: notMeasured, detail: detail)
        }

        let state = await stage.request(["cmd": "state"], timeout: 3)
        _ = judge(state, await orders(since: start, began: began, goesOn: true))
        _ = await stage.waitFor(from: start, timeout: Self.late) { $0.kind == "active" && $0.bool("isActive") == true }
        let last = await stage.request(["cmd": "state"], timeout: 3)
        return judge(last, await orders(since: start, began: began, settle: 0))
    }
}
