import AppKit

/// Clicks into window B of ProbeTarget while another application, here ProbeDriver itself, is in front.
/// The bound was fixed on 2026-12-25 before any count: no window of the target passes a window of another
/// application, by the list of the window server, and the target is never activated.
///   other-app-gate [--part PART] [--trials N]
///     --part    survey   every case twice, under the setting "survey", which never counts
///               count    one click on a view that accepts the first click (default); 200 are needed
///               scroll   a scroll that names its window
///               command  a button, a toolbar item and a check box without a target, after B was made the main window
///     --trials  1...1000; one run does at most 50, so repeat it until the series is complete
///   other-app-gate --self-test   checks the logic against a simulated target; no screen, no permission
enum OtherAppGate {
    struct Case: Equatable {
        enum Action: Equatable {
            case click(FocusShape)
            case scroll(namesWindow: Bool)
            case press(FocusControl, afterMain: Bool)
        }

        let sub: String
        let name: String
        let action: Action

        var loggedVariant: String? { ["variants", "command", "commandMainB"].contains(sub) ? name : nil }
        var acceptsFirstMouse: Bool { if case .click(let shape) = action { shape.acceptsFirstMouse } else { false } }
        var control: FocusControl? { if case .press(let control, _) = action { control } else { nil } }
        /// Cases of the survey that only say what happens.
        var isInformation: Bool { ["variants", "command"].contains(sub) }

        @MainActor
        func perform(_ trial: FocusTrial) async -> FocusOutcome {
            var outcome = switch action {
            case .click(let shape): await trial.clickBehind(shape)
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
        static let scroll = Case(sub: "scroll", name: "named", action: .scroll(namesWindow: true))
        static let survey: [Case] = [
            Case(sub: "variants", name: "plain", action: .click(FocusShape())),
            Case(sub: "variants", name: "firstMouse", action: .click(FocusShape(acceptsFirstMouse: true))),
            Case(sub: "variants", name: "command", action: .click(FocusShape(command: true))),
            Case(sub: "variants", name: "commandFirstMouse", action: .click(FocusShape(acceptsFirstMouse: true, command: true))),
            Case(sub: "variants", name: "scrollPlain", action: .scroll(namesWindow: false)),
            Case(sub: "variants", name: "scrollNamed", action: .scroll(namesWindow: true)),
            Case(sub: "command", name: "button", action: .press(.button, afterMain: false)),
            Case(sub: "command", name: "toolbar", action: .press(.toolbar, afterMain: false)),
            Case(sub: "command", name: "checkBox", action: .press(.checkBox, afterMain: false)),
        ] + commands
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
        guard let log = GateLog(gate: "other-app-click", settings: ["series": options.series], planned: options.planned)
        else { return ExitCode.failure }
        let rig: FocusRig
        switch await FocusRig.start(log, showing: Set(options.cases.compactMap(\.control)).subtracting([.button]).map(\.rawValue).sorted()) {
        case .over(let code): return code
        case .ready(let ready): rig = ready
        }
        await OverlayStage.startAppKit()
        let cover = CoverWindow(over: rig.frameOfB)

        var valid = 0, passes = 0, attempts = 0, lostState = false
        var fates: [String: [String: Int]] = [:]
        while valid < options.planned && attempts < options.planned + max(2, options.planned / 10) {
            attempts += 1
            let next = options.cases[valid % options.cases.count]
            let before: ProbeEvent, wasReset: Bool
            do {
                (before, wasReset) = try await prepare(next, rig, cover)
            } catch {
                return FocusRig.stop(error, log)
            }
            if log.displaysChanged { return FocusRig.stopForDisplays() }
            let holds = preconditions(
                before, windows: LiveServerWatch.windows(), target: rig.session.pid, cover: cover.number, b: rig.spots.covered.window)
            if holds.values.contains(false) {
                if valid > 0 { lostState = true }
                log.skip(sub: next.sub, preconditions: holds, variant: next.loggedVariant)
                continue
            }
            let trial = log.start(sub: next.sub, preconditions: holds, variant: next.loggedVariant)
            var outcome = await next.perform(FocusTrial(
                stage: rig.session, hands: rig.hands, before: before, spot: rig.spots.covered, server: rig.server,
                miss: next.isInformation ? nil : { trial.fail($0) }))
            outcome.detail["madeAMainBefore"] = wasReset
            if let fate = outcome.detail["fate"] as? String { fates["\(next.sub) \(next.name)", default: [:]][fate, default: 0] += 1 }
            if !outcome.pass { await Task.yield() }
            if trial.end(pass: outcome.pass, metrics: outcome.metrics, notMeasured: outcome.notMeasured, detail: outcome.detail) {
                valid += 1
                if outcome.pass { passes += 1 }
            }
        }
        log.finish(detail: ["fates": fates])
        Run.say("other-app-gate: \(valid)/\(options.planned) valid, \(passes) passed")
        return valid == options.planned && passes == valid && !lostState ? ExitCode.ok : ExitCode.failure
    }

    /// Puts ProbeDriver in front and its window over B. A is made the main window of the target again only
    /// after a trial that changed that, because the call could itself change what the next click does.
    @MainActor
    private static func prepare(
        _ next: Case, _ rig: FocusRig, _ cover: CoverWindow
    ) async throws -> (state: ProbeEvent, wasReset: Bool) {
        let session = rig.session
        _ = try await FocusRig.answer(["cmd": "set", "acceptsFirstMouse": next.acceptsFirstMouse, "stallOnKeyChangeMs": 0], session)
        let state = try await FocusRig.answer(["cmd": "state"], session)
        if state.bool("active") == true || state.int("frontmostPid") != Int(getpid()) {
            let mark = session.mark
            _ = try await FocusRig.answer(["cmd": "yield", "pid": Int(getpid())], session)
            if state.bool("active") == true {
                _ = await session.waitFor(from: mark, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == false }
            }
        }
        let a = rig.numberOfA, b = rig.spots.covered.window
        let isOrdered = ServerOrder.isInFront(a, of: b, in: LiveServerWatch.windows()), main = await rig.hands.mainWindow()
        let needsReset = !isOrdered || main != "A"
        if needsReset { _ = await rig.hands.ax(.main("A")) }
        cover.bringForward()
        _ = await OverlayStage.wait(0.5) {
            let windows = LiveServerWatch.windows()
            return NSApplication.shared.isActive && ServerOrder.isInFront(cover.number, of: b, in: windows) && ServerOrder.isInFront(a, of: b, in: windows)
        }
        return (try await FocusRig.answer(["cmd": "state"], session), needsReset)
    }

    static func preconditions(
        _ state: ProbeEvent, windows: [Int], target: pid_t, cover: Int, b: Int, driver: pid_t = getpid()
    ) -> [String: Bool] {
        [
            "targetInactive": state.bool("active") == false && state.int("frontmostPid") != Int(target),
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
    private static let calm: [String: Double] = ["activations": 0, "passedWindows": 0]

    /// One click on B while another application is in front.
    func clickBehind(_ shape: FocusShape) async -> FocusOutcome {
        let start = stage.mark, began = hands.now
        server?.start()
        let posted = await hands.click(shape, at: spot)
        await arrival(of: "leftMouseUp", from: start)
        let after = await stage.request(["cmd": "state"], timeout: 3)
        let orders = await orders(since: start, began: began)
        let facts = FocusFacts(stage.events(since: start), before: before, spot: spot, now: hands.now)
        return settled(
            ["deliveries": Double(facts.deliveries)], wanted: ["deliveries": 1], facts, after, orders,
            untried: posted && ![.neverArrived, .arrivedWithoutTag].contains(facts.fate)
                ? [:] : ["deliveries": "no press with the tag reached ProbeTarget (posted \(posted))"],
            detail: ["posted": posted, "fate": facts.fate.rawValue, "presses": facts.pressDetail])
    }

    /// One scroll over B while another application is in front.
    func scrollBehind(namesWindow: Bool) async -> FocusOutcome {
        let start = stage.mark, began = hands.now
        server?.start()
        let posted = hands.scroll(at: spot, namesWindow: namesWindow)
        _ = await stage.waitFor(from: start, timeout: Self.signal) { Self.isAtCanvas("scrollWheel", $0) }
        let after = await stage.request(["cmd": "state"], timeout: 3)
        let orders = await orders(since: start, began: began)
        let events = stage.events(since: start)
        let arrived = events.filter { $0.string("at") == "app" && $0.string("type") == "scrollWheel" && $0.bool("tagged") == true }
        return settled(
            ["deliveries": Double(events.filter { Self.isAtCanvas("scrollWheel", $0) }.count)], wanted: ["deliveries": 1],
            FocusFacts(events, before: before, spot: spot, now: hands.now), after, orders,
            untried: posted ? [:] : ["deliveries": "the scroll could not be created"],
            detail: ["posted": posted, "arrivedIn": arrived.map { $0.string("win") ?? "none" }])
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
        let after = await stage.request(["cmd": "state"], timeout: 3)
        let orders = await orders(since: start, began: began)
        let events = stage.events(since: start)
        let receivers = events.filter { $0.kind == "command" }.map { $0.string("win") ?? "none" }
        var metrics: [String: Double] = [
            "pressed": error == 0 ? 1 : 0,
            "commandsInPressedWindow": Double(receivers.filter { $0 == "B" }.count),
            "commandsInOtherWindow": Double(receivers.filter { $0 != "B" }.count),
        ]
        var wanted: [String: Double] = ["pressed": 1, "commandsInPressedWindow": 1, "commandsInOtherWindow": 0]
        if afterMain {
            metrics["mainIsB"] = main == "B" ? 1 : 0
            wanted["mainIsB"] = 1
        }
        let why = "the accessibility call on the control failed (\(error))"
        return settled(
            metrics, wanted: wanted, FocusFacts(events, before: before, spot: spot, now: hands.now), after, orders,
            untried: error == 0 ? [:] : ["commandsInPressedWindow": why, "commandsInOtherWindow": why],
            detail: [
                "receivers": receivers, "pressError": Int(error), "mainError": Int(mainError),
                "mainBefore": mainBefore ?? "none", "mainAtPress": main ?? "none",
            ])
    }

    /// Adds what every trial behind another application must keep. A case that only informs and was not
    /// tried did not lose; where the case has to work, the same is a failure.
    private func settled(
        _ metrics: [String: Double], wanted: [String: Double], _ facts: FocusFacts, _ after: ProbeEvent?,
        _ orders: (served: ServerOrder, detail: [String: Any])?, untried: [String: String], detail: [String: Any]
    ) -> FocusOutcome {
        let isActive = after?.bool("active") != false
        var metrics = metrics, notMeasured: [String: String] = [:], detail = detail
        metrics["activations"] = Double(max(facts.activations, isActive ? 1 : 0))
        if let orders, orders.served.reads > 1 {
            metrics["passedWindows"] = Double(orders.served.passed(by: Set(windowNames.keys)))
            detail["orders"] = orders.detail
        } else {
            notMeasured["passedWindows"] = "the list of the window server was not read"
        }
        let wanted = wanted.merging(Self.calm) { $1 }
        for (name, good) in wanted where metrics[name].map({ $0 != good }) == true { miss?([name: metrics[name]!]) }
        if metrics["passedWindows"] == nil { miss?([:]) }
        if miss == nil {
            for (name, why) in untried {
                metrics[name] = nil
                notMeasured[name] = why
            }
        }
        return FocusOutcome(pass: metrics == wanted, metrics: metrics, notMeasured: notMeasured, detail: detail)
    }
}
