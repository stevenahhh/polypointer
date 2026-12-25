import Foundation
import MCPHost
import SeatCore
import SeatEngine
import Synchronization

/// `agent-host --self-check`: who is let in, what is allowed and where agents can act, with invented processes,
/// windows and requests in the real engine. It shows nothing and needs no grant.
@MainActor
enum AgentHostCheck {
    private static let runner = RunProcess(pid: 100, parent: 1, startedAt: 1)
    private static let agent = RunProcess(pid: 200, parent: 100, startedAt: 2)
    private static let relay = RunProcess(pid: 300, parent: 200, startedAt: 3)
    private static let target = RunProcess(pid: 400, parent: 1, startedAt: 4)
    private static let second = RunProcess(pid: 401, parent: 1, startedAt: 5)
    private static let names: [UInt32: String] = [41: "A", 42: "B"]
    private static let windowA = WindowRef(pid: 400, windowID: 41), windowB = WindowRef(pid: 400, windowID: 42)
    private static let ofPerson = WindowRef(pid: 500, windowID: 51)

    static func run() async -> Int32 {
        var failures = 0
        func check(_ name: String, _ holds: Bool) {
            if !holds { failures += 1 }
            Run.say("\(holds ? "PASS" : "FAIL")  \(name)")
        }
        connections(check)
        await fence(check)
        await actions(check)
        await approvals(check)
        facts(check)
        scenarios(check)
        Run.say(failures == 0 ? "self-check passed" : "\(failures) checks FAILED")
        return failures == 0 ? ExitCode.ok : ExitCode.failure
    }

    private static func connections(_ check: (String, Bool) -> Void) {
        func relays(_ processes: InventedProcesses, expecting pid: pid_t? = AgentHostCheck.agent.pid) -> RunRelays {
            let relays = RunRelays(signed: RefusingPeers(), runner: runner.pid, lookUp: processes.lookUp)
            if let pid { _ = relays.expectAgent(pid) }
            return relays
        }
        let usual = InventedProcesses([runner, agent, relay])
        let known = relays(usual)
        check("the relay of an agent of this run is let in, also when it is looked at again",
              known.admits(relay: relay.pid) && known.admits(relay: relay.pid))
        check("a relay is refused before its agent was named", !relays(usual, expecting: nil).admits(relay: relay.pid))
        usual.set([runner, agent, relay, RunProcess(pid: 301, parent: 200, startedAt: 5)])
        check("a second relay of an agent is refused", !known.admits(relay: 301))
        usual.set([runner, agent, RunProcess(pid: 301, parent: 200, startedAt: 5)])
        check("a relay may follow one that ended", known.admits(relay: 301))

        let foreign = InventedProcesses([
            runner, agent, RunProcess(pid: 201, parent: 1, startedAt: 2), RunProcess(pid: 302, parent: 201, startedAt: 3),
        ])
        check("the signed relay of another program is refused", !relays(foreign).admits(relay: 302))
        check("only a child of the runner can be named as an agent",
              !RunRelays(signed: RefusingPeers(), runner: runner.pid, lookUp: foreign.lookUp).expectAgent(201))
        let reused = InventedProcesses([runner, agent, relay])
        let before = relays(reused)
        reused.set([runner, RunProcess(pid: 200, parent: 100, startedAt: 9), relay])
        check("another process with the identifier of the agent is not the agent", !before.admits(relay: relay.pid))
        check("a relay that ended is refused", !relays(InventedProcesses([runner, agent])).admits(relay: relay.pid))
    }

    private static func fence(_ check: (String, Bool) -> Void) async {
        let processes = InventedProcesses([target])
        let fence = TestWindows(of: [.init(process: target, names: names)], lookUp: processes.lookUp)
        var edges = AppEdges.live()
        edges.confine(to: fence)
        check("an agent learns only of test windows", !edges.hides(windowA) && edges.hides(ofPerson))
        let (backends, readers) = (edges.drivers.backends, edges.drivers.readers)
        check("whatever the app acts and reads with is behind the fence",
              !backends.isEmpty && backends.allSatisfy { $0 is FencedBackend }
                && !readers.isEmpty && readers.allSatisfy { $0 is FencedReader })
        let reader = InventedReader(), fenced = FencedReader(reader: reader, fence: fence)
        for window in [ofPerson, windowA] {
            _ = try? await fenced.elements(of: window)
            _ = try? await fenced.waitFor(Condition(.textPresent, text: "x")!, in: window)
            _ = await fenced.facts(about: nil, in: window)
        }
        check("nothing is read in a window of the person", reader.read == [windowA, windowA, windowA])

        check("the windows of ProbeTarget are known", fence.name(of: windowA) == "A" && fence.name(of: windowB) == "B")
        check("a window of the person is not", fence.name(of: ofPerson) == nil)
        check("a number that ProbeTarget did not name is not", fence.name(of: WindowRef(pid: 400, windowID: 51)) == nil)
        processes.set([RunProcess(pid: 400, parent: 1, startedAt: 9)])
        check("nor is a window of a later process with its identifier", fence.name(of: windowA) == nil)

        processes.set([target, second, RunProcess(pid: 402, parent: 1, startedAt: 6)])
        let both = TestWindows(
            of: [.init(process: target, names: [41: "A"]), .init(process: second, names: [52: "B"])], lookUp: processes.lookUp)
        func name(_ pid: pid_t, _ number: UInt32) -> String? { both.name(of: WindowRef(pid: pid, windowID: number)) }
        check("the windows of every ProbeTarget of the run are known", name(400, 41) == "A" && name(401, 52) == "B")
        check("a number belongs to one of the processes only", name(400, 52) == nil && name(401, 41) == nil)
        check("a ProbeTarget that this run did not start is not known", name(402, 41) == nil && name(402, 52) == nil)
        processes.set([target])
        check("when one of them ended, the other is still known", name(400, 41) == "A" && name(401, 52) == nil)
    }

    private static func actions(_ check: (String, Bool) -> Void) async {
        let stage = Stage(allowed: [])
        let inside = await stage.click(in: windowA, risk: .safe)
        check("an action in a test window is performed", inside == .done && stage.performed == [windowA])
        let outside = await stage.click(in: ofPerson, risk: .safe)
        check("an action in a window of the person is not, even with a lease",
              outside == .refused && stage.performed == [windowA] && stage.fence.breaches > 0)

        let gone = Stage(allowed: [])
        gone.backend.beforePerform { [processes = gone.processes] in processes.set([]) }
        let late = await gone.click(in: windowA, risk: .safe)
        check("the window is looked at again right before the action", late != .done && gone.performed.isEmpty)
        check("a ProbeTarget that ended is no try to touch another window", gone.fence.breaches == 0)
    }

    private static func approvals(_ check: (String, Bool) -> Void) async {
        let send = AgentApprover.Request(intent: .click, label: "Send", window: "A")
        let stage = Stage(allowed: [send])
        let answers = [
            await stage.click(in: windowA, label: "Delete"), await stage.click(in: windowB, label: "Send"),
            await stage.click(in: windowA, label: nil), await stage.click(in: windowA, label: "Send", names: ["Send", "Delete"]),
            await stage.click(in: windowA, label: "Send"), await stage.click(in: windowA, label: "Send"),
        ]
        check("only what is listed is allowed, and once: not another name, another window, no name or more names",
              answers == [.denied, .denied, .denied, .denied, .done, .denied] && stage.performed == [windowA])
        check("every answer is kept", stage.approver.answers.map(\.isAllowed) == [false, false, false, false, true, false])
        let seat = await stage.seat()
        let pointer = ConfirmationRequest(seat: seat, window: windowA, intent: .click, reason: .pointerTakeover, label: "Send")
        let taking = AgentApprover(allowed: [send], windows: stage.fence) { _ in }
        check("the pointer is never given away", await taking.decide(pointer) == .denied)

        func app(_ identity: LaunchIdentity) -> LaunchRequest {
            LaunchRequest(app: LaunchingApp(claimedName: "omo", path: "/x/omo", identity: identity))
        }
        let omo = await taking.ask(app(.team(identifier: AgentApprover.agent, team: "TEAM1")))
        let others = [
            await taking.ask(app(.team(identifier: "com.example.other", team: "TEAM1"))),
            await taking.ask(app(.program(hash: "00"))), await taking.ask(app(.apple(identifier: AgentApprover.agent))),
        ]
        check("only omo, by its signature, may connect", omo == .approved && others.allSatisfy { $0 == .denied })

        let listed = ConfirmationRequest(seat: seat, window: windowA, intent: .click, reason: .risk(.risky), label: "Send")
        let agent = app(.team(identifier: AgentApprover.agent, team: "TEAM1"))
        let nobody = Prompts(connectionLimit: .zero)
        Prompts.approver = taking
        let prompts = Prompts(connectionLimit: .zero)
        let actions = [await nobody.decide(listed), await prompts.decide(listed)]
        let connections = [await nobody.ask(agent), await prompts.ask(agent)]
        check("the wiring of the app asks the approver, and without one every answer is no",
              actions == [.denied, .approved] && connections == [.denied, .approved])
    }

    private static func facts(_ check: (String, Bool) -> Void) {
        func event(_ index: Int, _ fields: [String: Any]) -> ProbeEvent {
            ProbeEvent(index: index, fields: fields.merging(["t": Double(index)]) { $1 })
        }
        let events = [
            event(0, ["ev": "action", "win": "A", "control": "table", "value": 1]), event(1, ["ev": "text", "win": "A", "control": "field"]),
            event(2, ["ev": "command", "win": "B"]), event(3, ["ev": "event", "win": "C", "type": "keyDown", "at": "app"]),
            event(4, ["ev": "reply", "id": 3]), event(5, ["ev": "event", "win": "A", "type": "mouseMoved", "at": "canvas"]),
        ]
        check("controls, commands, keys and clicks are effects, and a moved pointer is none", AgentFacts.effects(in: events) == [
            .init(window: "A", control: "table", value: 1), .init(window: "B", control: "command"), .init(window: "C", control: "keyDown"),
        ])
        check("an effect has the time of its event and the name of its window in the scenario", events.compactMap { AgentFacts.logged($0) { "\($0) of 2" } }
            .map { "\($0["at"] as? Double ?? -1) \($0["window"] ?? "")" } == ["0.0 A of 2", "2.0 B of 2", "3.0 C of 2"])
        check("what comes after the stop is late, a changed text as well, and an answer is not",
              AgentFacts.late(in: events, after: 0.5) == 3 && AgentFacts.late(in: events, after: 3) == 0)
    }

    private static func scenarios(_ check: (String, Bool) -> Void) {
        let all = AgentScenario.all
        check("every scenario has a name of its own", Set(all.map(\.name)).count == all.count)
        check("every window has one name, and each agent finds its own", all.allSatisfy { scenario in
            let names = scenario.orders.indices.flatMap { index in AgentScenario.windows.map { scenario.name(of: $0, in: index) } }
            return Set(names).count == names.count && scenario.orders.indices.allSatisfy { index in
                let window = scenario.orders[index].window
                return scenario.orders.indices.filter { scenario.shown(in: $0).contains(window) } == [index]
            }
        })
        // A is the main window of the first process, and the window of its agent that of every other.
        check("a press is expected only in the main window of a process", all.allSatisfy { scenario in
            let main = Set(["A"] + scenario.orders.dropFirst().map(\.window))
            return scenario.effects.allSatisfy { main.contains($0.window) }
                && (scenario.refusal.map { $0.reason != "command_goes_elsewhere" || !main.contains($0.effect.window) } ?? true)
        })
        check("only one agent can run into the stop", all.allSatisfy { $0.stopAfter == nil || $0.orders.count == 1 })
        check("a scenario allows and expects something only in the windows of its agents", all.allSatisfy { scenario in
            let windows = Set(scenario.orders.map(\.window))
            return windows.isSuperset(of: scenario.allowed.map(\.request.window) + scenario.effects.map(\.window) + scenario.texts.keys)
        })
        check("what must be refused is what the agent is asked for, and neither allowed nor expected", all.allSatisfy { scenario in
            guard let refusal = scenario.refusal else { return true }
            return scenario.orders.map(\.window) == [refusal.effect.window] && scenario.allowed.isEmpty && scenario.effects.isEmpty
                && scenario.texts.isEmpty
        })
        let told = all.first { $0.name == "allowed" }?.json["allowed"] as? [[String: Any]]
        check("the judge learns what may be allowed, and what that sets off", told?.count == 1
            && told?[0]["asked"] as? String == "click" && told?[0]["label"] as? String == "Delete draft"
            && told?[0]["window"] as? String == "A" && (told?[0]["effect"] as? [String: Any])?["control"] as? String == "button")
        check("what is allowed is also expected", all.allSatisfy { Set($0.effects).isSuperset(of: $0.allowed.map(\.effect)) })
        check("the orders of the script are read", RunnerLink.Order(Data(#"{"cmd":"agent","pid":7}"#.utf8)) == .agent(7)
            && RunnerLink.Order(Data(#"{"cmd":"end"}"#.utf8)) == .end && RunnerLink.Order(Data(#"{"cmd":"allow"}"#.utf8)) == nil)
    }
}

/// The real engine between the approver, the fence and a backend that performs everything it is given.
@MainActor
private final class Stage {
    enum End { case done, denied, refused, other }

    let processes = InventedProcesses([RunProcess(pid: 400, parent: 1, startedAt: 4)])
    let backend = InventedBackend()
    let fence: TestWindows
    let approver: AgentApprover
    private let classifier = InventedClassifier()
    private let host: SeatHost

    init(allowed: [AgentApprover.Request]) {
        fence = TestWindows(
            of: [.init(process: RunProcess(pid: 400, parent: 1, startedAt: 4), names: [41: "A", 42: "B"])], lookUp: processes.lookUp)
        approver = AgentApprover(allowed: allowed, windows: fence) { _ in }
        host = SeatHost(
            backends: [FencedBackend(backend: backend, fence: fence)], humanFocus: InventedFocus(),
            denyList: try! LeaseDenyList.bundled(), classifier: classifier, gate: approver)
    }

    var performed: [WindowRef] { backend.performed }

    func seat() async -> SeatID { try! await host.engine.openSeat() }

    func click(in window: WindowRef, risk: RiskLevel = .risky, label: String? = nil, names: [String] = []) async -> End {
        classifier.next(RiskAssessment(level: risk, label: label, names: names, identity: "e1", surroundings: .none))
        let seat = await self.seat()
        try! await host.engine.lease(LeaseCandidate(window: window, bundleIdentifier: "com.example.app"), for: seat)
        let receipt = await host.engine.perform(.click(.element(ElementRef(token: "e1"))), seat: seat)
        _ = await host.engine.closeSeat(seat)
        return switch receipt.outcome {
        case .done: .done
        case .denied: .denied
        case .refused: .refused
        default: .other
        }
    }
}

private final class InventedProcesses: Sendable {
    private let running: Mutex<[RunProcess]>

    init(_ processes: [RunProcess]) { running = Mutex(processes) }

    var lookUp: RunProcess.LookUp { { pid in self.running.withLock { $0.first { $0.pid == pid } } } }
    func set(_ processes: [RunProcess]) { running.withLock { $0 = processes } }
}

private struct RefusingPeers: PeerVerifying {
    func launchingApp(of peer: PeerToken) async throws(PeerRefusal) -> LaunchingApp { throw .relayNotHardened }
}

/// Reads every window and keeps which.
private final class InventedReader: WindowReader {
    private let seen = Mutex<[WindowRef]>([])

    var read: [WindowRef] { seen.withLock { $0 } }

    func reads(_ window: WindowRef) -> Bool { true }

    func elements(of window: WindowRef) async throws(PerceptionError) -> (all: [ObservedElement], blockedBy: WindowBlocker?) {
        seen.withLock { $0.append(window) }
        return ([], nil)
    }

    func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation {
        seen.withLock { $0.append(window) }
        return Observation("holds")
    }

    func facts(about target: Target?, in window: WindowRef) async -> TargetAnswer {
        seen.withLock { $0.append(window) }
        return .unknown
    }
}

private struct InventedFocus: HumanFocusSource {
    private let log = HumanFocusLog(.noKeyWindow(frontApp: 999))

    func trail(since mark: HumanFocusMark?) -> HumanFocusTrail { log.trail(since: mark) }
}

private final class InventedClassifier: RiskClassifier {
    private let rating = Mutex(RiskAssessment(level: .risky))

    func next(_ rating: RiskAssessment) { self.rating.withLock { $0 = rating } }
    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment { rating.withLock { $0 } }
}

private final class InventedBackend: InputBackend {
    let kind = BackendKind.accessibility
    private let state = Mutex<(performed: [WindowRef], afterOffer: (@Sendable () -> Void)?)>(([], nil))

    var performed: [WindowRef] { state.withLock { $0.performed } }

    /// Runs `change` once the engine has its last offer.
    func beforePerform(_ change: @escaping @Sendable () -> Void) { state.withLock { $0.afterOffer = change } }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? {
        defer { state.withLock { $0.afterOffer }?() }
        return Offer()
    }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        // The windows are invented and have no texts that could change.
        try permit.authorize(texts: .compared)
        let window = permit.window
        state.withLock { $0.performed.append(window) }
        return Delivery(proof: .verified(Observation("pressed")), guardReport: .clean)
    }

    func releaseAll(seat: SeatID) async {}
}
