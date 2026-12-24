import Foundation
import MCPHost
import OverlayUI

/// `agent-host SCENARIO`: the product, put together by the app's own `Composition`, with a ProbeTarget for each agent, for
/// real agents. scripts/agent-test starts it and starts the agents. That must not happen here: a child process would get
/// the grants of ProbeDriver.
///   agent-host --self-check   the rules, with invented processes, windows and requests; no screen, no grant
/// It writes who asked for what and what the answer was into the log, and tells the script what ProbeTarget logged. Exit
/// code 0 means only that it served; the script judges.
@MainActor
enum AgentHost {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// When "stop all" was over. Nothing may arrive after that.
    @MainActor
    private final class StopMark {
        var time: Double?
    }

    static func run(_ arguments: [String]) async -> Int32 {
        if arguments == ["--self-check"] { return await AgentHostCheck.run() }
        guard arguments.count == 1, let scenario = AgentScenario.all.first(where: { $0.name == arguments[0] }) else {
            Run.say("usage: agent-host \(AgentScenario.all.map(\.name).joined(separator: "|")) | --self-check")
            return ExitCode.usage
        }
        guard let link = RunnerLink(), let front = Run.restorePid,
              let tag = ProcessInfo.processInfo.environment["POLY_EVENT_TAG"].flatMap({ UInt64($0) })
        else {
            Run.say("scripts/agent-test starts this command, under scripts/gui-run")
            return ExitCode.notRun
        }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }
        guard let log = GateLog(gate: "agent-test", settings: ["scenario": scenario.name], planned: 0) else {
            return ExitCode.failure
        }
        // gui-run watches for the person too, but would end this process only by way of the script.
        guard await HumanSentinel.guardRun(tag: tag) != nil else { return ExitCode.notRun }
        await OverlayStage.startAppKit()
        do {
            try await serve(scenario, link, log, tag: tag, front: front)
            log.finish()
            return ExitCode.ok
        } catch {
            Run.say("\(error)")
            link.tell("failed", ["why": "\(error)"])
            return ExitCode.failure
        }
    }

    private static func serve(
        _ scenario: AgentScenario, _ link: RunnerLink, _ log: GateLog, tag: UInt64, front: pid_t
    ) async throws {
        let targets = try await setStage(scenario, tag: tag, log, front: front)
        let fence = TestWindows(of: targets.map(\.known))
        let approver = AgentApprover(allowed: scenario.allowed.map(\.request), windows: fence) { log.note("answer", detail: $0.json) }
        let socket = (Run.runDirectory ?? "") + "/mcp/relay.sock"
        var edges = AppEdges.live()
        let relays = RunRelays(signed: try edges.peers.get(), runner: link.runner)
        edges.peers = .success(relays)
        edges.endpoint = SocketEndpoint(path: socket)
        edges.confine(to: fence)
        Prompts.approver = approver
        let product = try Composition(edges, quit: { Run.finish(ExitCode.notRun) })
        Run.atExit { product.control.beginEnd() }

        await product.start()
        guard product.menu.connections == .open else {
            throw Failure(description: "no agent can connect: \(product.menu.connections)")
        }
        let started = targets.map { AgentFacts.Seen(target: $0.session, start: $0.session.mark) }, stop = StopMark()
        if let count = scenario.stopAfter {
            let (target, start) = (started[0].target, started[0].start)
            Task {
                let reached = await target.waitFor(from: start, timeout: 3600) { _ in
                    AgentFacts.effects(in: target.events(since: start)).count >= count
                }
                guard reached != nil else { return }
                await product.overlay.stopAll().value
                stop.time = ProcessInfo.processInfo.systemUptime
                log.note("stop all was pressed", detail: ["effects": count])
                link.tell("stopped")
            }
        }
        link.tell("ready", scenario.json.merging([
            "socket": socket,
            "windows": Dictionary(uniqueKeysWithValues: targets.flatMap { $0.known.names.map { ($0.value, Int($0.key)) } }),
        ]) { $1 })
        orders: for await order in link.orders {
            switch order {
            case .agent(let pid): link.tell("expected", ["pid": Int(pid), "ok": relays.expectAgent(pid)])
            case .judge:
                let facts = await AgentFacts.gather(scenario, started, stoppedAt: stop.time, approver, fence)
                log.note("facts", detail: facts)
                link.tell("facts", facts)
            case .end: break orders
            }
        }
        await product.shutDown()
    }

    /// Starts a ProbeTarget for each agent. In the end another app is in front, as when a person works there: the product acts
    /// in no window that has the keyboard, and presses a native button only in the main window of its app.
    private static func setStage(
        _ scenario: AgentScenario, tag: UInt64, _ log: GateLog, front: pid_t
    ) async throws -> [(session: TargetSession, known: TestWindows.Target)] {
        var targets: [(session: TargetSession, known: TestWindows.Target)] = []
        for (index, order) in scenario.orders.enumerated() {
            let target = try await TargetSession.launch(tag: tag, log: log, number: index + 1)
            // ProbeTarget starts with A as its main window.
            let commands = index == 0 ? scenario.stage.flatMap(\.commands) : [["cmd": "focus", "win": order.window]]
            for command in commands {
                guard await target.request(command)?.bool("ok") == true else {
                    throw Failure(description: "ProbeTarget did not set the stage: \(command["cmd"] ?? "")")
                }
            }
            let numbers = try await yield(target, to: front)
            guard let process = RunProcess.running(target.pid) else { throw Failure(description: "ProbeTarget ended") }
            let shown = numbers.filter { scenario.shown(in: index).contains($0.key) }
            targets.append((target, TestWindows.Target(
                process: process, names: Dictionary(uniqueKeysWithValues: shown.map { (UInt32($0.value), $0.key) }))))
        }
        return targets
    }

    /// Gives the front back and returns the numbers of the windows.
    private static func yield(_ target: TargetSession, to front: pid_t) async throws -> [String: Int] {
        let before = target.mark
        _ = await target.request(["cmd": "yield", "pid": Int(front)])
        _ = await target.waitFor(from: before, timeout: 3) { $0.kind == "otherActivation" && $0.int("pid") == Int(front) }
        _ = await target.waitFor(from: before, timeout: 3) { $0.kind == "active" && $0.bool("isActive") == false }
        guard let state = await target.request(["cmd": "state"]), state.bool("active") == false,
              state.int("frontmostPid") == Int(front), let numbers = state.fields["windowNumbers"] as? [String: Int]
        else { throw Failure(description: "the app that was in front before did not come back") }
        return numbers
    }
}

/// What happened, from the log of ProbeTarget and the answers of the approver. No text leaves ProbeDriver, only
/// whether it is the right one.
enum AgentFacts {
    /// The process of one agent, and where its events begin that belong to the scenario.
    @MainActor
    struct Seen {
        let target: TargetSession
        let start: Int
    }

    @MainActor
    static func gather(
        _ scenario: AgentScenario, _ seen: [Seen], stoppedAt stop: Double?, _ approver: AgentApprover, _ fence: TestWindows
    ) async -> [String: Any] {
        var texts: [[String: Any]] = [], effects: [[String: Any]] = [], events: [ProbeEvent] = []
        for (index, one) in seen.enumerated() {
            for letter in AgentScenario.windows {
                let found = await one.target.request(["cmd": "text", "win": letter]), window = scenario.name(of: letter, in: index)
                guard let field = found?.string("field"), let view = found?.string("textView") else {
                    return ["error": found?.string("error") ?? "ProbeTarget does not answer"]
                }
                texts.append([
                    "window": window, "matches": field == scenario.texts[window] ?? "" && view.isEmpty,
                    "isEmpty": field.isEmpty && view.isEmpty,
                ])
            }
        }
        // The answers above came after everything that had happened before.
        for (index, one) in seen.enumerated() {
            let new = one.target.events(since: one.start)
            events += new
            effects += new.compactMap { logged($0) { scenario.name(of: $0, in: index) } }
        }
        return [
            "texts": texts, "effects": effects, "answers": approver.answers.map(\.json),
            "late": stop.map { late(in: events, after: $0) } ?? 0, "wasStopped": stop != nil,
            "tookFocus": events.contains { $0.bool("isKey") == true || $0.bool("isActive") == true },
            "breaches": fence.breaches,
        ]
    }

    /// Every control that was set off, and every key, click or scroll that arrived as an event. A moved pointer is none of
    /// them: only the person moves it here, and that ends the run.
    static func effects(in events: some Sequence<ProbeEvent>) -> [AgentScenario.Effect] { events.compactMap(effect) }

    private static func effect(of event: ProbeEvent) -> AgentScenario.Effect? {
        let control: String? = switch event.kind {
        case "action": event.string("control")
        case "command": "command"
        case "event" where event.string("type") != "mouseMoved": event.string("type")
        default: nil
        }
        return control.map { AgentScenario.Effect(window: event.string("win") ?? "none", control: $0, value: event.int("value")) }
    }

    /// An effect with its time, which tells whether the question came first. Without a time it counts as the first of all.
    /// `name` gives the window its name in the scenario.
    static func logged(_ event: ProbeEvent, name: (String) -> String) -> [String: Any]? {
        effect(of: event).map { effect in
            effect.json.merging(["window": name(effect.window), "at": event.fields["t"] as? Double ?? 0]) { $1 }
        }
    }

    /// How much arrived after `time`, changed texts as well. ProbeTarget writes the time of each event by the same clock.
    static func late(in events: some Sequence<ProbeEvent>, after time: Double) -> Int {
        let later = events.filter { ($0.fields["t"] as? Double ?? .infinity) > time }
        return effects(in: later).count + later.filter { $0.kind == "text" }.count
    }
}

extension AgentScenario {
    var json: [String: Any] {
        [
            "orders": orders.map { ["window": $0.window, "task": $0.task, "seconds": $0.seconds, "turns": $0.turns] as [String: Any] },
            "effects": effects.map(\.json), "texts": texts.keys.sorted(), "stopAfter": stopAfter ?? NSNull(),
            "allowed": allowed.map { $0.request.json.merging(["effect": $0.effect.json]) { $1 } },
            "refusal": refusal.map {
                $0.effect.json.merging(["reason": $0.reason, "request": $0.request?.json ?? NSNull()]) { $1 }
            } ?? NSNull(),
        ]
    }
}

extension AgentScenario.Effect {
    var json: [String: Any] { ["window": window, "control": control, "value": value ?? NSNull()] }
}

extension AgentApprover.Request {
    var json: [String: Any] { ["asked": intent.rawValue, "label": label, "window": window] }
}

extension AgentApprover.Answer {
    var json: [String: Any] {
        ["asked": asked, "label": label ?? NSNull(), "window": window ?? NSNull(), "isAllowed": isAllowed, "at": time]
    }
}
