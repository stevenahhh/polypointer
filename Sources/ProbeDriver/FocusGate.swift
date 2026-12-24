import Foundation

/// Why a click on window B is lost while A of the same app is key, and which restore gives A the focus back.
///   focus-gate [--part PART] [--recipe SHAPE+RESTORE] [--trials N] [--variants A,B] [--passing A,B] [--stall-ms MS]
///     --part      survey    what is still open, every case twice, under the setting "survey", which never counts
///                 cause     the variants of FocusShape.causes, which differ in one factor from the one they are compared with
///                 restore   the shape of the recipe with each way of restoring
///                 recipe    the recipe itself (default), every fifth trial on a view that accepts the first click
///                 scroll, hover, command; clicks into other applications are in other-app-gate
///     --recipe    a shape of FocusShape.causes and a restore, such as keyAXMain+axMain (the default).
///                 It must click once on every view, so keyPrimer, clickState2 and clicks without a window are refused
///     --trials    1...1000; one run does at most 50, so repeat it until the series is complete
///     --variants  only these cases of the part, in turn
///     --passing   variants of the parts cause and restore that must pass; a miss counts as a failure
///     --stall-ms  drill: ProbeTarget hangs that long at every focus change. Exit 0 when each late one is reported
///   focus-gate --self-test   checks the logic against a simulated target; no screen, no permission
enum FocusGate {
    enum Case: Equatable {
        case click(sub: String, FocusVariant)
        case pointer(sub: String, variant: String, type: String, exposed: Bool, namesWindow: Bool)
        case command(FocusControl)

        var sub: String {
            switch self {
            case .click(let sub, _), .pointer(let sub, _, _, _, _): sub
            case .command: "untargetedCommand"
            }
        }

        var variant: String? {
            switch self {
            case .click(_, let variant): variant.name
            case .pointer(_, let name, _, _, _): name
            case .command(let control): control.rawValue
            }
        }

        var shape: FocusShape {
            switch self {
            case .click(_, let variant): variant.shape
            case .pointer(_, _, _, let exposed, _): FocusShape(exposed: exposed)
            case .command: FocusShape()
            }
        }

        /// The checker takes a variant only where it judges variants. Elsewhere the detail names it.
        var loggedVariant: String? { ["variants", "recipe"].contains(sub) ? variant : nil }

        @MainActor
        func perform(_ trial: FocusTrial) async -> FocusOutcome {
            var outcome = switch self {
            case .click(_, let variant): await trial.click(variant)
            case .pointer(_, _, let type, _, let namesWindow): await trial.pointer(type, namesWindow: namesWindow)
            case .command(let control): await trial.command(control)
            }
            if let variant { outcome.detail["variant"] = variant }
            return outcome
        }
    }

    struct Options {
        static let batch = 50
        var recipe = "keyAXMain+axMain"
        var stallMs = 0
        var passing: Set<String> = []
        var cases: [Case] = []
        var planned = batch

        /// Nil with a reason on standard error when the arguments make no sense.
        static func parse(_ arguments: [String]) -> Options? {
            var options = Options()
            var part = "recipe", trials: Int?, names: [String]?
            var rest = arguments.makeIterator()
            while let flag = rest.next() {
                guard let value = rest.next() else { return refuse("\(flag) needs a value") }
                switch flag {
                case "--part": part = value
                case "--recipe": options.recipe = value
                case "--trials":
                    guard let n = Int(value), (1...1000).contains(n) else { return refuse("--trials takes 1 to 1000") }
                    trials = n
                case "--variants": names = value.split(separator: ",").map(String.init)
                case "--passing": options.passing = Set(value.split(separator: ",").map(String.init))
                case "--stall-ms":
                    guard let n = Int(value), n > Int(FocusTrial.leaseMs), n <= 1000 else {
                        return refuse("--stall-ms takes more than \(Int(FocusTrial.leaseMs)) and at most 1000")
                    }
                    options.stallMs = n
                default: return refuse("unknown option \(flag)")
                }
            }
            let halves = options.recipe.split(separator: "+").map(String.init)
            guard halves.count == 2, let restore = FocusRestore(rawValue: halves[1]),
                  let shape = FocusShape.causes.first(where: { $0.name == halves[0] })?.shape,
                  shape.canBeRecipe
            else { return refuse("not a recipe: \(options.recipe)") }
            guard var chosen = cases(part, shape, restore) else { return refuse("unknown part \(part)") }
            if let names {
                let known = chosen
                chosen = names.compactMap { name in known.first { $0.variant == name } }
                guard chosen.count == names.count, !names.isEmpty else { return refuse("unknown variant") }
            }
            guard options.passing.isSubset(of: chosen.filter { $0.sub == "variants" }.compactMap(\.variant)) else {
                return refuse("--passing names a variant that does not run")
            }
            options.cases = chosen
            options.planned = min(trials ?? batch, batch)
            if part == "survey" {
                options.cases = chosen + chosen
                guard options.cases.count <= batch else { return refuse("a survey of \(chosen.count) cases does not fit one run") }
                options.planned = min(trials ?? batch, options.cases.count)
                options.recipe = "survey"
            }
            return options
        }

        private static func refuse(_ reason: String) -> Options? {
            Run.say("focus-gate: \(reason)")
            return nil
        }

        private static func cases(_ part: String, _ shape: FocusShape, _ restore: FocusRestore) -> [Case]? {
            let causes = FocusShape.causes.map {
                Case.click(sub: "variants", FocusVariant(name: $0.name, shape: $0.shape, restore: restore))
            }
            let restores = FocusRestore.allCases.map {
                Case.click(sub: "variants", FocusVariant(name: "restore-\($0.rawValue)", shape: shape, restore: $0))
            }
            func pointer(_ sub: String, _ type: String, _ prefix: String = "", namesWindow: Bool = true) -> [Case] {
                [("covered", false), ("exposed", true)].map {
                    .pointer(sub: sub, variant: prefix + $0.0, type: type, exposed: $0.1, namesWindow: namesWindow)
                }
            }
            let commands = [Case.command(.button), .command(.checkBox)]
            let named = pointer("scroll", "scrollWheel", "named-"), hover = pointer("hover", "mouseMoved")
            let scroll = pointer("scroll", "scrollWheel", namesWindow: false) + named
            switch part {
            case "survey":
                // What the surveys of 2026-12-25 left open: the order by the window server, Command, a named scroll.
                let open = [
                    "baseline", "firstMouse", "keyPrimer", "keyAXMain", "command", "commandFirstMouse", "globalPoint", "globalPointKeyAXMain",
                ]
                return open.compactMap { name in causes.first { $0.variant == name } }
                    + restores.filter { $0.variant == "restore-axRaise" } + named + commands
            case "cause": return causes
            case "restore": return restores
            case "recipe":
                var eager = shape
                eager.acceptsFirstMouse = true
                let plain = Case.click(
                    sub: "recipe", FocusVariant(name: "refusesFirstMouse", shape: shape, restore: restore))
                return [.click(sub: "recipe", FocusVariant(name: "acceptsFirstMouse", shape: eager, restore: restore))]
                    + Array(repeating: plain, count: 4)
            case "scroll": return scroll
            case "hover": return hover
            case "command": return commands
            default: return nil
            }
        }
    }

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        if arguments == ["--self-test"] { return await FocusGateChecks.run() }
        guard let options = Options.parse(arguments) else { return ExitCode.usage }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }

        guard let log = GateLog(
            gate: "same-app-focus", settings: ["recipe": options.recipe, "stallMs": options.stallMs],
            planned: options.planned)
        else { return ExitCode.failure }
        log.note("variants that must pass", detail: ["names": options.passing.sorted()])
        let rig: FocusRig
        switch await FocusRig.start(log, showing: options.cases.contains(.command(.checkBox)) ? ["checkBox"] : []) {
        case .over(let code): return code
        case .ready(let ready): rig = ready
        }
        let session = rig.session, spots = rig.spots

        var valid = 0, passes = 0, attempts = 0, reportedLate = 0, lostState = false
        var previousEnd = session.mark
        var fates: [String: [String: Int]] = [:], lastCase: Case?
        while valid < options.planned && attempts < options.planned + max(2, options.planned / 10) {
            attempts += 1
            let next = options.cases[valid % options.cases.count]
            let before: ProbeEvent
            do {
                before = try await prepare(next, options, session)
            } catch {
                return FocusRig.stop(error, log)
            }
            if log.displaysChanged { return FocusRig.stopForDisplays() }
            let aIsInFront = await OverlayStage.wait(0.5) {
                ServerOrder.isInFront(rig.numberOfA, of: spots.covered.window, in: LiveServerWatch.windows())
            }
            let preconditions = Self.preconditions(before, pid: session.pid, serverHasAInFront: aIsInFront)
            if preconditions.values.contains(false) {
                let interference = session.interference(since: previousEnd)
                if valid > 0 && interference.isEmpty { lostState = true }
                log.skip(sub: next.sub, preconditions: preconditions,
                         interference: next.sub == "recipe" ? interference : [], variant: next.loggedVariant)
                _ = await session.request(["cmd": "focus", "win": "A"])
                _ = await session.waitFor(from: session.mark, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == true }
                previousEnd = session.mark
                continue
            }

            lastCase = next
            let mark = session.mark
            let trial = log.start(sub: next.sub, preconditions: preconditions, variant: next.loggedVariant)
            let mustPass = next.sub != "variants" || options.passing.contains(next.variant ?? "")
            var spot = next.shape.exposed ? spots.exposed : spots.covered
            if next.sub == "hover" { spot = spot.moved(by: attempts.isMultiple(of: 2) ? 3 : -3) }  // a move must move
            let focus = FocusTrial(
                stage: session, hands: rig.hands, before: before, spot: spot, server: rig.server,
                miss: mustPass ? { trial.fail($0) } : nil)
            let outcome = await next.perform(focus)
            if let fate = outcome.detail["fate"] as? String { fates["\(next.sub) \(next.variant ?? "")", default: [:]][fate, default: 0] += 1 }
            let counted = trial.end(
                pass: outcome.pass, metrics: outcome.metrics, notMeasured: outcome.notMeasured,
                interference: next.sub == "recipe" ? session.interference(since: mark) : [], detail: outcome.detail)
            if counted {
                valid += 1
                if outcome.pass { passes += 1 }
                if outcome.detail["restoredLate"] as? Bool == true && !outcome.pass { reportedLate += 1 }
            }
            previousEnd = mark
        }

        if valid > 0, let last = lastCase {
            let end = session.mark, endTime = ProcessInfo.processInfo.systemUptime
            _ = await session.waitFor(from: end, timeout: Self.lateChange) { Self.takesFocusFromA($0) }
            guard let state = await session.request(["cmd": "state"]) else {
                return FocusRig.stop(FocusMissing("ProbeTarget did not answer after the last trial"), log)
            }
            let holds = Self.lastLook(
                state, session.events(since: end), pid: session.pid,
                serverHasAInFront: ServerOrder.isInFront(rig.numberOfA, of: spots.covered.window, in: LiveServerWatch.windows()))
            if holds.values.contains(false) {
                let change = session.events(since: end).first(where: Self.takesFocusFromA)?.fields["t"] as? Double
                log.note("the focus was lost after the last trial", detail: [
                    "msAfterLastTrial": ((change ?? ProcessInfo.processInfo.systemUptime) - endTime) * 1000,
                ])
                let interference = last.sub == "recipe" ? session.interference(since: end) : []
                log.skip(sub: last.sub, preconditions: holds, interference: interference, variant: last.loggedVariant)
                if interference.isEmpty { lostState = true }
            }
        }

        log.finish(detail: ["fates": fates])
        Run.say("focus-gate: \(valid)/\(options.planned) valid, \(passes) passed, \(reportedLate) restored late")
        guard valid == options.planned, !lostState else { return ExitCode.failure }
        if options.stallMs > 0 { return passes == 0 && reportedLate == valid ? ExitCode.ok : ExitCode.failure }
        return passes == valid ? ExitCode.ok : ExitCode.failure
    }

    /// Gives A a known text and selection and sets what the case needs, then reads the state. It never gives
    /// A the focus: a focus that an earlier trial lost must show up as a failed precondition.
    @MainActor
    private static func prepare(_ next: Case, _ options: Options, _ session: TargetSession) async throws -> ProbeEvent {
        _ = try await FocusRig.answer([
            "cmd": "set", "acceptsFirstMouse": next.shape.acceptsFirstMouse, "stallOnKeyChangeMs": options.stallMs,
        ], session)
        _ = try await FocusRig.answer(["cmd": "prepare", "win": "A", "text": "probe text", "selection": [2, 3]], session)
        return try await FocusRig.answer(["cmd": "state"], session)
    }

    /// How long the last trial is watched for an effect that comes late. An earlier one shows in the next trial.
    private static let lateChange = 0.5

    static func takesFocusFromA(_ event: ProbeEvent) -> Bool {
        event.kind == "key" && event.string("win") == "A" && event.bool("isKey") == false
            || event.kind == "active" && event.bool("isActive") == false
    }

    /// The preconditions once more, after the last trial. A focus that was lost meanwhile and came back is lost too.
    static func lastLook(
        _ state: ProbeEvent, _ since: ArraySlice<ProbeEvent>, pid: pid_t, serverHasAInFront: Bool
    ) -> [String: Bool] {
        var holds = preconditions(state, pid: pid, serverHasAInFront: serverHasAInFront)
        if since.contains(where: takesFocusFromA) { holds["aKey"] = false }
        return holds
    }

    static func preconditions(_ state: ProbeEvent, pid: pid_t, serverHasAInFront: Bool) -> [String: Bool] {
        [
            "targetActive": state.bool("active") == true,
            "targetFrontmost": state.int("frontmostPid") == Int(pid),
            "aKey": state.string("key") == "A",
            "aFront": (state.fields["order"] as? [String])?.first == "A" && serverHasAInFront,
        ]
    }
}
