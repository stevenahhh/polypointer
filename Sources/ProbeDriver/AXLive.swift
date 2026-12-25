import AppKit
import AXDriver
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine
import SystemKit

/// The accessibility driver of the product on a real screen: the real engine, a lease, the risk check, the permit, the
/// driver and the receipt, with the approval given by the harness as `events` does it. Only the accessibility driver is a
/// backend here; the driver for events has its own command. Only ProbeTarget, never another application.
///   ax-live --press N      N presses (default 50, up to 500, in batches of 50) of the button "Press" in window B, which
///                          ProbeDriver covers while it is in front. ProbeTarget counts them: each exactly once
///   ax-live --text N       N insertions of a text into the field of B, the same numbers. The field holds exactly that text
///   ax-live --replaced N   N presses (default 20) of a reference to a button that ProbeTarget exchanged after `observe`:
///                          each is refused as `staleElement`, and nothing is pressed
///   ax-live --same-app N   N presses (default 20) on B while the person uses ProbeTarget (A is its key window): each is
///                          refused as `commandGoesElsewhere`, which is what the driver promises for a window that is not the main one
///   ax-live --windows      nothing is pressed: when accessibility and the driver show the windows of ProbeTarget after its start
///                          (see `AXLiveWindows`)
///   ax-live --dry          nothing is pressed: every check of both looks of the driver is evaluated for press, text, replaced and
///                          same-app, and for a list, a check box, a toolbar, a secure field and a pop-up; each that would refuse is
///                          listed (see `AXLiveDry`)
///   ax-live --self-check   the bounds against planted faults; no screen, no permission
/// All but the last need `gui-run --log-dir DIR`.
///
/// Bounds, fixed on 2026-12-25 before any run; `judge` has them and `--self-check` tries each against a planted fault.
/// Every round: the receipt and what ProbeTarget logged agree (see `isRight`). Every batch: no round is wrong, no action
/// arrives after its round, the application in front, its key window and the pointer are as before, and no key event
/// arrives in ProbeTarget. The person's keys are neither read nor made.
enum AXLive {
    enum Scenario: String { case press, text, replaced, sameApp }

    enum Mode: Equatable {
        case press(Int), text(Int), replaced(Int), sameApp(Int)

        var parts: (scenario: Scenario, count: Int) {
            switch self {
            case .press(let count): (.press, count)
            case .text(let count): (.text, count)
            case .replaced(let count): (.replaced, count)
            case .sameApp(let count): (.sameApp, count)
            }
        }
    }

    /// Rounds in one trial of the log.
    static let batch = 50

    static func parse(_ arguments: [String]) -> Mode? {
        guard let name = arguments.first, arguments.count <= 2 else { return nil }
        func count(or standard: Int, upTo limit: Int) -> Int? {
            guard arguments.count == 2 else { return standard }
            return Int(arguments[1]).flatMap { (1...limit).contains($0) ? $0 : nil }
        }
        switch name {
        case "--press": return count(or: batch, upTo: 500).map(Mode.press)
        case "--text": return count(or: batch, upTo: 500).map(Mode.text)
        case "--replaced": return count(or: 20, upTo: 200).map(Mode.replaced)
        case "--same-app": return count(or: 20, upTo: 200).map(Mode.sameApp)
        default: return nil
        }
    }

    /// The sizes of the batches of a run: all of `batch`, and the rest.
    static func sizes(of count: Int) -> [Int] {
        (0..<(count + batch - 1) / batch).map { min(batch, count - $0 * batch) }
    }

    // MARK: What was found, and the bounds

    /// One action through the engine, and what ProbeTarget logged meanwhile.
    struct Round {
        var answer: Events.Answer
        /// Lines "action" of the button of B from the start of the round until its answer and a wait for the line.
        var actions = 0
        /// The field of B holds exactly the text that was sent. Nil when it was not read.
        var textHolds: Bool?
        /// Key events that arrived in ProbeTarget.
        var keys = 0
    }

    /// What the application in front, the key window and the pointer did around a batch.
    struct Around {
        var activations = 0
        var keyChanges = 0
        var isFrontSame = false
        var isKeySame = false
        var isMainSame = false
        var isPointerSame = false

        var isCalm: Bool { activations == 0 && keyChanges == 0 && isFrontSame && isKeySame && isMainSame && isPointerSame }

        /// An answer of ProbeTarget that is not there counts as a change, because nothing then says that it stayed. The key
        /// window is as ProbeTarget reports it, which is "none" while another application is in front. `main` is the main window
        /// read through accessibility, as the preconditions read it.
        init(
            _ events: ArraySlice<ProbeEvent>, before: ProbeEvent, after: ProbeEvent?, main: (before: String?, after: String?),
            pointer: (before: CGPoint, after: CGPoint), driver: pid_t = getpid()
        ) {
            // ProbeTarget tells of every activation but its own, and of its own becoming active or not.
            activations = events.count { $0.kind == "active" || ($0.kind == "otherActivation" && $0.int("pid") != Int(driver)) }
            keyChanges = events.count { $0.kind == "key" }
            isFrontSame = before.int("frontmostPid") != nil && after?.int("frontmostPid") == before.int("frontmostPid")
            isKeySame = before.string("key") != nil && after?.string("key") == before.string("key")
            isMainSame = main.before != nil && main.after == main.before
            isPointerSame = pointer.before == pointer.after
        }
    }

    /// The preconditions of a batch with ProbeTarget behind ProbeDriver: those of `events` from `Events.look`, and that ProbeTarget
    /// has no key window, which is what AppKit gives an application that is not in front.
    static func behindHolds(_ found: [String: Bool], state: ProbeEvent) -> [String: Bool] {
        found.merging(["targetHasNoKeyWindow": state.string("key") == "none"]) { $1 }
    }

    /// For each precondition that did not hold: what it asks for, and what ProbeTarget and the screen reported.
    static func unmet(
        _ holds: [String: Bool], state: ProbeEvent, main: String?, driver: pid_t = getpid()
    ) -> [String: [String: String]] {
        func text(_ value: Any?) -> String { value.map { "\($0)" } ?? "not reported" }
        let front = "front pid \(text(state.int("frontmostPid")))", key = "key window \(text(state.string("key")))"
        return Dictionary(uniqueKeysWithValues: holds.filter { !$0.value }.map { name, _ in
            let (asked, found) = switch name {
            case "driverInFront": ("front pid \(driver)", front)
            case "targetInactive": ("not active, not in front", "active \(text(state.bool("active"))), \(front)")
            case "keyIsA": ("key window A", key)
            case "targetHasNoKeyWindow": ("key window none", key)
            case "targetInFront": ("front pid \(text(state.int("pid")))", front)
            case let name where name.hasPrefix("mainIs"): ("main window \(name.dropFirst(6))", "main window \(text(main))")
            default: ("holds", "does not hold")
            }
            return (name, ["asked": asked, "found": found])
        })
    }

    static func actions(in events: ArraySlice<ProbeEvent>) -> Int { events.count(where: FocusTrial.isButtonAction) }

    static func keys(in events: ArraySlice<ProbeEvent>) -> Int {
        events.count { $0.kind == "event" && ["keyDown", "keyUp"].contains($0.string("type")) }
    }

    /// A round that is as the product promises.
    static func isRight(_ round: Round, in scenario: Scenario) -> Bool {
        let answer = round.answer
        switch scenario {
        case .press: return answer.isDone && answer.isClean && round.actions == 1
        case .text:
            return answer.isDone && answer.isClean && round.textHolds == true && round.actions == 0 && round.keys == 0
        case .replaced: return !answer.isDone && answer.refusal == .staleElement && round.actions == 0
        case .sameApp: return !answer.isDone && answer.refusal == .commandGoesElsewhere && round.actions == 0
        }
    }

    struct Verdict {
        var passes: Bool
        var metrics: [String: Double]
        var endings: [String: Int]
        /// The first rounds that were not right, counted from 1.
        var wrong: [Int]
        /// Where the rounds that were not right ended in the checks of the driver, and the steps of the first one.
        var endedAt: [String: Int]
        var firstSteps: [String]
    }

    /// `late` is what ProbeTarget logged in the batch beyond the sum of its rounds, an action that came after its round.
    static func judge(_ scenario: Scenario, _ rounds: [Round], late: Int, around: Around) -> Verdict {
        var metrics: [String: Double] = [
            "rounds": Double(rounds.count), "right": Double(rounds.count { isRight($0, in: scenario) }),
            "done": Double(rounds.count(where: \.answer.isDone)), "actions": Double(rounds.reduce(0) { $0 + $1.actions }),
            "late": Double(late), "activations": Double(around.activations), "keyChanges": Double(around.keyChanges),
            "frontChanged": around.isFrontSame ? 0 : 1, "keyChanged": around.isKeySame ? 0 : 1,
            "mainChanged": around.isMainSame ? 0 : 1, "pointerMoved": around.isPointerSame ? 0 : 1,
        ]
        switch scenario {
        case .press:
            metrics["lost"] = Double(rounds.count { $0.actions == 0 })
            metrics["doubled"] = Double(rounds.reduce(0) { $0 + max(0, $1.actions - 1) })
        case .text:
            metrics["wrongText"] = Double(rounds.count { $0.textHolds != true })
            metrics["keysInTarget"] = Double(rounds.reduce(0) { $0 + $1.keys })
        case .replaced:
            metrics["pressedOnReplaced"] = Double(rounds.reduce(0) { $0 + $1.actions })
            metrics["notStale"] = Double(rounds.count { $0.answer.refusal != .staleElement })
        case .sameApp:
            metrics["pressed"] = Double(rounds.reduce(0) { $0 + $1.actions })
            metrics["notRefusedAsPromised"] = Double(rounds.count { $0.answer.refusal != .commandGoesElsewhere })
        }
        let endings = Dictionary(rounds.map { ($0.label, 1) }, uniquingKeysWith: +)
        let wrong = rounds.enumerated().filter { !isRight($1, in: scenario) }.prefix(5).map { $0.offset + 1 }
        let notRight = rounds.filter { !isRight($0, in: scenario) }
        return Verdict(
            passes: !rounds.isEmpty && metrics["right"] == metrics["rounds"] && late == 0 && around.isCalm, metrics: metrics,
            endings: endings, wrong: wrong, endedAt: Dictionary(notRight.map { ($0.answer.endedAt, 1) }, uniquingKeysWith: +),
            firstSteps: notRight.first?.answer.steps ?? [])
    }

    // MARK: The run

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        if arguments == ["--self-check"] { return await AXLiveCheck.run() }
        if arguments == ["--windows"] { return await AXLiveWindows.run() }
        if arguments == ["--dry"] { return await AXLiveDry.run() }
        guard let mode = parse(arguments) else {
            Run.say("usage: ax-live --press N | --text N | --replaced N | --same-app N | --windows | --dry | --self-check, N from 1 to 500 (200 for the middle two)")
            return ExitCode.usage
        }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }
        let (scenario, count) = mode.parts, sizes = sizes(of: count)
        guard let log = GateLog(gate: "ax-live", settings: ["case": scenario.rawValue], planned: sizes.count) else { return ExitCode.failure }
        let rig: FocusRig
        switch await FocusRig.start(log) {
        case .over(let code): return code
        case .ready(let ready): rig = ready
        }
        do {
            let agent = try await Agent(rig)
            let code = scenario == .sameApp
                ? try await sameApp(sizes, rig, agent, log) : try await covered(scenario, sizes, rig, agent, log)
            await agent.leave()
            return code
        } catch {
            return FocusRig.stop(error, log)
        }
    }

    /// ProbeDriver is in front with a window over B, as the application the person uses. B is the main window of ProbeTarget,
    /// and the one that becomes key when the person returns to it: a button that may send a command is pressed only in such a
    /// window. While another application is in front ProbeTarget has no key window, so none is asked for.
    @MainActor
    private static func covered(_ scenario: Scenario, _ sizes: [Int], _ rig: FocusRig, _ agent: Agent, _ log: GateLog) async throws -> Int32 {
        _ = try await FocusRig.answer(["cmd": "key", "win": "B"], rig.session)
        await OverlayStage.startAppKit()
        let cover = CoverWindow(over: rig.frameOfB)
        await Events.comeToFront(rig)
        try await Events.makeMain("B", rig, cover)
        return try await measure(scenario, sizes, rig, agent, log) { mark in
            let (state, found) = try await Events.look(rig, cover, rig.spots.covered, since: mark, main: "B")
            return (state, behindHolds(found, state: state))
        }
    }

    /// The person uses ProbeTarget: its window A is the key one, and ProbeTarget is in front.
    @MainActor
    private static func sameApp(_ sizes: [Int], _ rig: FocusRig, _ agent: Agent, _ log: GateLog) async throws -> Int32 {
        let session = rig.session, a = WindowRef(pid: session.pid, windowID: UInt32(rig.numberOfA))
        return try await measure(.sameApp, sizes, rig, agent, log) { _ in
            let state = try await FocusRig.answer(["cmd": "state"], session)
            return (state, [
                "personIsInA": await agent.services.personIsIn(a), "keyIsA": state.string("key") == "A",
                "targetInFront": state.int("frontmostPid") == Int(session.pid),
            ])
        }
    }

    /// One trial of the log per batch. `look` gives the state of ProbeTarget and the preconditions, given the mark from which
    /// what happened since the last batch is looked at.
    @MainActor
    private static func measure(
        _ scenario: Scenario, _ sizes: [Int], _ rig: FocusRig, _ agent: Agent, _ log: GateLog,
        look: (Int) async throws -> (state: ProbeEvent, holds: [String: Bool])
    ) async throws -> Int32 {
        let session = rig.session
        let began = ProcessInfo.processInfo.systemUptime
        let settled = await AXLiveSettle.wait(
            look: { await agent.signature() }, pause: { try? await Task.sleep(for: AXLiveSettle.pause) },
            isOver: { ProcessInfo.processInfo.systemUptime - began > AXLiveSettle.seconds })
        let waited = ((ProcessInfo.processInfo.systemUptime - began) * 1000).rounded()
        log.note("settled", detail: ["looks": settled.looks, "waitedMs": waited, "isSettled": settled.isSettled])
        guard settled.isSettled else {
            Run.say("ax-live: window B kept changing for \(AXLiveSettle.seconds) s, so no round began")
            log.finish(detail: ["passedBatches": 0, "rounds": 0])
            return ExitCode.failure
        }
        var passed = 0, rounds = 0, mark = session.mark
        for (number, size) in sizes.enumerated() {
            let (before, holds) = try await look(mark), mainBefore = await rig.hands.mainWindow()
            if log.displaysChanged { return FocusRig.stopForDisplays() }
            guard !holds.values.contains(false) else {
                log.note("precondition", detail: ["batch": number + 1, "unmet": unmet(holds, state: before, main: mainBefore)])
                log.skip(sub: scenario.rawValue, preconditions: holds, variant: "batch \(number + 1)")
                Run.say("ax-live: stopped before batch \(number + 1): \(holds.filter { !$0.value }.keys.sorted().joined(separator: ", "))")
                break
            }
            let trial = log.start(sub: scenario.rawValue, preconditions: holds, variant: "batch \(number + 1)")
            mark = session.mark
            let pointer = NSEvent.mouseLocation
            var found: [Round] = []
            for _ in 0..<size { found.append(try await round(scenario, rounds + found.count, rig, agent)) }
            let after = await session.request(["cmd": "state"])
            let events = session.events(since: mark)
            let around = Around(
                events, before: before, after: after, main: (mainBefore, await rig.hands.mainWindow()),
                pointer: (pointer, NSEvent.mouseLocation))
            let verdict = judge(
                scenario, found, late: actions(in: events) - found.reduce(0) { $0 + $1.actions }, around: around)
            if !verdict.passes { trial.fail(verdict.metrics) }
            let counts = trial.end(
                pass: verdict.passes, metrics: verdict.metrics,
                detail: ["endings": verdict.endings, "wrongRounds": verdict.wrong, "endedAt": verdict.endedAt, "firstWrongSteps": verdict.firstSteps])
            rounds += size
            guard verdict.passes, counts else {
                Run.say("ax-live: batch \(number + 1) broke a bound; the log has it, rounds \(verdict.wrong) were not right, ended as \(verdict.endings) at \(verdict.endedAt)")
                break
            }
            passed += 1
        }
        log.finish(detail: ["passedBatches": passed, "rounds": rounds])
        Run.say("ax-live \(scenario.rawValue): \(passed)/\(sizes.count) batches passed, \(rounds) rounds")
        return passed == sizes.count ? ExitCode.ok : ExitCode.failure
    }

    /// Observes first, as an agent does, then acts. `number` counts the rounds of the run.
    @MainActor
    private static func round(_ scenario: Scenario, _ number: Int, _ rig: FocusRig, _ agent: Agent) async throws -> Round {
        let session = rig.session
        if scenario == .text {
            _ = try await FocusRig.answer(["cmd": "setText", "win": "B", "control": "field", "text": ""], session)
            let field = try await agent.element("AXTextField")
            // Not a text of anybody: it only has to be told apart from the one before.
            let text = "ax-live-\(number + 1)", mark = session.mark
            let answer = await agent.perform(.typeText(text, into: .element(field)))
            let read = await session.request(["cmd": "text", "win": "B"])
            let holds = read.flatMap { $0.string("error") == nil ? $0.string("field") == text : nil }
            let events = session.events(since: mark)
            return Round(answer: answer, actions: actions(in: events), textHolds: holds, keys: keys(in: events))
        }
        let button = try await agent.element("AXButton", named: "Press")
        if scenario == .replaced { _ = try await FocusRig.answer(["cmd": "button", "win": "B", "op": "replace"], session) }
        let pressed = actions(in: session.events[...]), mark = session.mark
        let expected = scenario == .press ? Condition(.textPresent, text: "Presses: \(pressed + 1)") : nil
        let answer = await agent.perform(.click(.element(button), expect: expected))
        if answer.isDone { _ = await session.waitFor(from: mark, timeout: FocusTrial.signal, FocusTrial.isButtonAction) }
        return Round(answer: answer, actions: actions(in: session.events(since: mark)))
    }

    // MARK: The agent

    /// A seat of the real engine with the accessibility driver of the product. It can reach window B of this run only.
    @MainActor
    private struct Agent {
        let services: SystemServices
        private let host: SeatHost
        private let seat: SeatID
        private let window: WindowRef
        private let accessibility: AccessibilityDriver
        private let trail: EventTrail

        init(_ rig: FocusRig) async throws(FocusMissing) {
            let clock = SystemEngineClock()
            window = WindowRef(pid: rig.session.pid, windowID: UInt32(rig.spots.covered.window))
            services = SystemServices(clock: clock)
            services.start()
            trail = EventTrail(clock: clock)
            accessibility = AccessibilityDriver(services: services, clock: clock, trail: trail)
            (host, seat) = try await Events.openSeat(on: window, backends: [accessibility], services: services, clock: clock)
        }

        func leave() async { _ = await host.engine.closeSeat(seat) }

        /// What the driver shows of window B, without the values that a round changes. Nil when it cannot be read.
        func signature() async -> [String]? {
            guard let content = try? await accessibility.observe(window) else { return nil }
            return content.elements.map { "\($0.role) \($0.label ?? "")" }
        }

        /// Observes B and returns the first element of that role, and name if given.
        func element(_ role: String, named name: String? = nil) async throws(FocusMissing) -> ElementRef {
            let content: WindowContent
            do {
                content = try await accessibility.observe(window)
            } catch {
                throw FocusMissing("window B could not be observed: \(error)")
            }
            guard let found = content.elements.first(where: { $0.role == role && (name == nil || $0.label == name) }) else {
                throw FocusMissing("B shows no \(role) \(name ?? "")")
            }
            return found.ref
        }

        func perform(_ intent: Intent) async -> Events.Answer {
            trail.begin()
            return Events.Answer(await host.engine.perform(intent, seat: seat), isPaused: false, trail: trail.steps)
        }
    }
}

extension AXLive.Round {
    /// How the receipt ended, short enough to count rounds by it.
    var label: String {
        answer.isDone ? "done" : answer.refusal.map { "\($0)" } ?? String(answer.receipt.prefix { $0 != "(" })
    }
}
