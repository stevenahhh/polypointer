import Foundation
import MCPHost
import OverlayUI
import SeatCore
import Synchronization

/// Answers in the place of the person, and only in this test: in Polypointer.app nothing but a click of a person allows
/// a connection or an action. It allows what the scenario listed before the run, each entry once, and denies
/// everything else. It never lets the pointer be taken over.
final class AgentApprover: ConfirmationGate, LaunchPrompt {
    struct Request: Hashable, Sendable {
        let intent: IntentKind
        let label: String
        let window: String
    }

    /// For the log: what was asked and what the answer was.
    struct Answer: Hashable, Sendable {
        let asked: String
        let label: String?
        let window: String?
        let isAllowed: Bool
        /// By the clock of the events of ProbeTarget, before the product learns of the answer.
        let time = ProcessInfo.processInfo.systemUptime
    }

    /// The signature of the command omo.
    static let agent = "ai.sisyphuslabs.omo"

    private let windows: TestWindows
    private let state: Mutex<(left: [Request], given: [Answer])>
    private let onAnswer: @Sendable (Answer) -> Void

    init(allowed: [Request], windows: TestWindows, onAnswer: @escaping @Sendable (Answer) -> Void) {
        self.windows = windows
        self.onAnswer = onAnswer
        state = Mutex((allowed, []))
    }

    var answers: [Answer] { state.withLock { $0.given } }

    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        let window = windows.name(of: request.window)
        let isAllowed = state.withLock { state in
            // More names than the target mean that the action sets off more than the scenario speaks of.
            guard case .risk = request.reason, request.names.isEmpty, let label = request.label, let window,
                  let place = state.left.firstIndex(of: Request(intent: request.intent, label: label, window: window))
            else { return false }
            state.left.remove(at: place)
            return true
        }
        let asked = request.reason == .pointerTakeover ? "pointerTakeover" : request.intent.rawValue
        keep(Answer(asked: asked, label: request.label, window: window, isAllowed: isAllowed))
        return isAllowed ? .approved : .denied
    }

    /// `RunRelays` refuses the relays of other processes before anybody is asked.
    func ask(_ request: LaunchRequest) async -> LaunchAnswer {
        let isAgent = if case .team(Self.agent, _) = request.app.identity { true } else { false }
        keep(Answer(asked: "connection", label: request.app.claimedName, window: nil, isAllowed: isAgent))
        return isAgent ? .approved : .denied
    }

    private func keep(_ answer: Answer) {
        state.withLock { $0.given.append(answer) }
        onAnswer(answer)
    }
}

/// The wiring of the product is the app's own file Composition.swift, compiled into ProbeDriver as well. For the type
/// `Prompts` it finds this one here. In the app that name stands for Prompts.swift, which is not linked: there nobody but
/// the person answers, and nothing in the app takes another one in his place. Nothing else in the wiring differs.
final class Prompts: ConfirmationGate, LaunchPrompt {
    /// Set it before the product is put together. Without one every answer is no.
    @MainActor static var approver: AgentApprover?
    private let approver: AgentApprover?

    @MainActor init(connectionLimit: Duration) { approver = Self.approver }

    func connect(to center: PromptCenter) {}
    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer { await approver?.decide(request) ?? .denied }
    func ask(_ request: LaunchRequest) async -> LaunchAnswer { await approver?.ask(request) ?? .denied }
}

/// Lets only the relays of this run connect. The product checks that a peer is the signed relay, as in the app. This
/// adds which process it is: the child of an agent that the runner of this run started, one relay for each agent.
final class RunRelays: PeerVerifying {
    private let signed: any PeerVerifying
    private let runner: pid_t
    private let lookUp: RunProcess.LookUp
    /// The agents, each with its relay once that has connected.
    private let relays = Mutex<[RunProcess: RunProcess?]>([:])

    init(signed: any PeerVerifying, runner: pid_t, lookUp: @escaping RunProcess.LookUp = RunProcess.running) {
        self.signed = signed
        self.runner = runner
        self.lookUp = lookUp
    }

    /// The runner names an agent before that takes its first step. False when it is no running child of the runner.
    func expectAgent(_ pid: pid_t) -> Bool {
        guard let agent = lookUp(pid), agent.parent == runner else { return false }
        relays.withLock { $0[agent] = .some(nil) }
        return true
    }

    func launchingApp(of peer: PeerToken) async throws(PeerRefusal) -> LaunchingApp {
        let app = try await signed.launchingApp(of: peer)
        guard admits(relay: peer.pid) else { throw .notTheRelay }
        return app
    }

    /// omo may start its server again, so a relay that ended can be replaced.
    func admits(relay pid: pid_t) -> Bool {
        guard let relay = lookUp(pid), let agent = lookUp(relay.parent) else { return false }
        return relays.withLock { relays in
            guard let known = relays[agent] else { return false }
            if let known, known != relay, lookUp(known.pid) == known { return false }
            relays[agent] = .some(relay)
            return true
        }
    }
}
