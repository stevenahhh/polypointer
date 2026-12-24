import Foundation

/// Why a click on window B is lost while A of the same app is key, and which restore gives A the focus back.
///   focus-gate [--part PART] [--recipe SHAPE+RESTORE] [--trials N] [--variants A,B] [--passing A,B] [--stall-ms MS]
///     --part      survey    every case twice, the inactive ones last, under the setting "survey": which ones are worth more trials
///                 cause     the variants of FocusShape.causes, which differ in one factor from the one they are compared with
///                 restore   the shape of the recipe with each way of restoring
///                 recipe    the recipe itself (default), every fifth trial on a view that accepts the first click
///                 inactive, scroll, hover, command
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
        case inactive(String, FocusShape)
        case pointer(sub: String, variant: String, type: String, exposed: Bool)
        case command

        var sub: String {
            switch self {
            case .click(let sub, _), .pointer(let sub, _, _, _): sub
            case .inactive: "inactiveApp"
            case .command: "untargetedCommand"
            }
        }

        var variant: String? {
            switch self {
            case .click(_, let variant): variant.name
            case .inactive(let name, _), .pointer(_, let name, _, _): name
            case .command: nil
            }
        }

        var shape: FocusShape {
            switch self {
            case .click(_, let variant): variant.shape
            case .inactive(_, let shape): shape
            case .pointer(_, _, _, let exposed): FocusShape(exposed: exposed)
            case .command: FocusShape()
            }
        }

        var needsInactiveTarget: Bool { sub == "inactiveApp" }

        /// The checker takes a variant only where it judges variants. Elsewhere the detail names it.
        var loggedVariant: String? { ["variants", "recipe"].contains(sub) ? variant : nil }

        @MainActor
        func perform(_ trial: FocusTrial) async -> FocusOutcome {
            var outcome = switch self {
            case .click(_, let variant): await trial.click(variant)
            case .inactive(_, let shape): await trial.inactive(shape)
            case .pointer(_, _, let type, _): await trial.pointer(type)
            case .command: await trial.command()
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
                // ProbeTarget may not get the front back after an inactive trial, so nothing comes after those.
                let others = chosen.filter { !$0.needsInactiveTarget }, last = chosen.filter(\.needsInactiveTarget)
                options.cases = others + others + last + last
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
            let inactive = [Case.inactive("plain", FocusShape()), .inactive("firstMouse", FocusShape(acceptsFirstMouse: true))]
            func pointer(_ sub: String, _ type: String) -> [Case] {
                [("covered", false), ("exposed", true)].map { .pointer(sub: sub, variant: $0.0, type: type, exposed: $0.1) }
            }
            let scroll = pointer("scroll", "scrollWheel"), hover = pointer("hover", "mouseMoved")
            switch part {
            case "survey":
                // The recipe's own restore already runs with the causes.
                return causes + restores.filter { $0.variant != "restore-\(restore.rawValue)" } + scroll + hover + [.command]
                    + inactive
            case "cause": return causes
            case "restore": return restores
            case "recipe":
                var eager = shape
                eager.acceptsFirstMouse = true
                let plain = Case.click(
                    sub: "recipe", FocusVariant(name: "refusesFirstMouse", shape: shape, restore: restore))
                return [.click(sub: "recipe", FocusVariant(name: "acceptsFirstMouse", shape: eager, restore: restore))]
                    + Array(repeating: plain, count: 4)
            case "inactive": return inactive
            case "scroll": return scroll
            case "hover": return hover
            case "command": return [.command]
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
        if options.cases.contains(where: \.needsInactiveTarget), Run.restorePid == nil {
            Run.say("no other app was in front, so ProbeTarget cannot be made inactive")
            return ExitCode.failure
        }

        let tag = UInt64.random(in: 1...UInt64.max)
        guard let log = GateLog(
            gate: "same-app-focus", settings: ["recipe": options.recipe, "stallMs": options.stallMs],
            planned: options.planned)
        else { return ExitCode.failure }
        log.note("variants that must pass", detail: ["names": options.passing.sorted()])
        guard let sentinel = await HumanSentinel.guardRun(tag: tag) else { return ExitCode.notRun }
        guard SyntheticInput(tag: tag).sessionTapProbe(), await sentinel.waitForTaggedEvents(atLeast: 1, timeout: 2) else {
            Run.say("the input sentinel did not observe its tagged probe event; human input detection is unproven")
            return ExitCode.failure
        }
        let session: TargetSession
        do {
            session = try await TargetSession.launch(tag: tag, log: log)
        } catch {
            Run.say("\(error)")
            return ExitCode.failure
        }
        // The app is still coming to the front when it says that it is ready.
        _ = await session.waitFor(from: 0, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == true }
        let spots: (covered: FocusSpot, exposed: FocusSpot)
        let hands: LiveFocusHands
        do {
            let layout = try await answer(["cmd": "layout"], session)
            log.note("layout", detail: ["windows": layout.fields["windows"] ?? "none"])
            spots = try FocusSpot.find(in: layout)
            let search = await LiveFocusHands.find(pid: session.pid, tag: tag)
            log.note("accessibility", detail: search.detail)
            hands = try search.hands.get()
        } catch {
            return stop(error, log)
        }

        var valid = 0, passes = 0, attempts = 0, reportedLate = 0, lostState = false
        var previousEnd = session.mark, wasInactive = false
        var fates: [String: [String: Int]] = [:]
        while valid < options.planned && attempts < options.planned + max(2, options.planned / 10) {
            attempts += 1
            let next = options.cases[valid % options.cases.count]
            let before: ProbeEvent
            do {
                before = try await prepare(next, options, session, log, comingBack: wasInactive)
            } catch {
                return stop(error, log)
            }
            if log.displaysChanged {
                // macOS may have moved the windows. A new run places and measures them again.
                Run.say("focus-gate stopped, the displays changed; run the same command again")
                GateLog.abortActive(.displaysChanged)
                return ExitCode.notRun
            }
            wasInactive = next.needsInactiveTarget
            let preconditions = Self.preconditions(next, before, pid: session.pid)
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

            let mark = session.mark
            let trial = log.start(sub: next.sub, preconditions: preconditions, variant: next.loggedVariant)
            let mustPass = next.sub != "variants" || options.passing.contains(next.variant ?? "")
            var spot = next.shape.exposed ? spots.exposed : spots.covered
            if next.sub == "hover" { spot = spot.moved(by: attempts.isMultiple(of: 2) ? 3 : -3) }  // a move must move
            let focus = FocusTrial(
                stage: session, hands: hands, before: before, spot: spot,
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

        log.finish(detail: ["fates": fates])
        Run.say("focus-gate: \(valid)/\(options.planned) valid, \(passes) passed, \(reportedLate) restored late")
        guard valid == options.planned, !lostState else { return ExitCode.failure }
        if options.stallMs > 0 { return passes == 0 && reportedLate == valid ? ExitCode.ok : ExitCode.failure }
        return passes == valid ? ExitCode.ok : ExitCode.failure
    }

    /// Gives A a known text and selection and sets what the case needs, then reads the state. It never gives
    /// A the focus, except after a case that needed another app in front: a focus that an earlier trial lost
    /// must show up as a failed precondition.
    @MainActor
    private static func prepare(
        _ next: Case, _ options: Options, _ session: TargetSession, _ log: GateLog, comingBack: Bool
    ) async throws -> ProbeEvent {
        _ = try await answer([
            "cmd": "set", "acceptsFirstMouse": next.shape.acceptsFirstMouse, "stallOnKeyChangeMs": options.stallMs,
        ], session)
        _ = try await answer(["cmd": "prepare", "win": "A", "text": "probe text", "selection": [2, 3]], session)
        let state = try await answer(["cmd": "state"], session)
        let isActive = state.bool("active") == true
        let mark = session.mark
        if next.needsInactiveTarget, isActive, let pid = Run.restorePid {
            // A refusal shows as a precondition that fails, and the other cases still run.
            let reply = await session.request(["cmd": "yield", "pid": Int(pid)])
            if reply?.bool("ok") != true { log.note("ProbeTarget did not give the front away") }
            _ = await session.waitFor(from: mark, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == false }
        } else if comingBack && !next.needsInactiveTarget {
            _ = try await answer(["cmd": "focus", "win": "A"], session)
            if !isActive {
                _ = await session.waitFor(from: mark, timeout: 2) { $0.kind == "active" && $0.bool("isActive") == true }
            }
        } else {
            return state
        }
        return try await answer(["cmd": "state"], session)
    }

    /// The reply of ProbeTarget, or an error that names the command it did not carry out.
    @MainActor
    private static func answer(_ command: [String: Any], _ session: TargetSession) async throws(FocusMissing) -> ProbeEvent {
        let name = command["cmd"] as? String ?? ""
        guard let reply = await session.request(command) else { throw FocusMissing("ProbeTarget did not answer \(name)") }
        guard reply.string("error") == nil, reply.bool("ok") != false else {
            throw FocusMissing("ProbeTarget refused \(name): \(reply.string("error") ?? "it answered ok false")")
        }
        return reply
    }

    @MainActor
    private static func stop(_ missing: any Error, _ log: GateLog) -> Int32 {
        log.note("stopped", detail: ["missing": "\(missing)"])
        Run.say("focus-gate stopped, \(missing)")
        return ExitCode.failure
    }

    static func preconditions(_ next: Case, _ state: ProbeEvent, pid: pid_t) -> [String: Bool] {
        if next.needsInactiveTarget {
            return ["targetInactive": state.bool("active") == false && state.int("frontmostPid") != Int(pid)]
        }
        return [
            "targetActive": state.bool("active") == true,
            "targetFrontmost": state.int("frontmostPid") == Int(pid),
            "aKey": state.string("key") == "A",
            "aFront": (state.fields["order"] as? [String])?.first == "A",
        ]
    }
}
