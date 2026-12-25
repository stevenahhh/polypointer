import Foundation
import SeatCore
import SeatEngine

/// Who signed a program, as the caller verified on its running code.
public enum ProgramSigner: Hashable, Sendable {
    /// Part of macOS. Apple chose the identifier.
    case apple(identifier: String)
    /// A developer team that Apple issued a certificate to. The team chose the identifier, which can
    /// be that of a program of somebody else.
    case team(identifier: String, team: String)
    /// Nobody known. Every other build is another program.
    case unproven
}

/// A program that wants to connect agents, as found from its process.
public struct ConnectingApp: Hashable, Sendable {
    public let signer: ProgramSigner
    /// What the program calls itself. Anyone can choose any name.
    public let claimedName: String?
    public let path: String?

    public init(signer: ProgramSigner, claimedName: String?, path: String?) {
        self.signer = signer
        self.claimedName = claimedName
        self.path = path
    }
}

public enum PromptAnswer: Hashable, Sendable {
    case approved
    /// A click on "Don't Allow" that `HardwareInputPolicy` accepted.
    case denied
    /// Nobody answered: timeout, cancellation, "stop all", or shutdown.
    /// Treat it as a denial, but do not remember it as the human's decision.
    case unanswered
    /// The human was not asked: this program or others asked recently, or too many questions are
    /// open. Do not remember it either.
    case onHold
}

enum PromptSubject: Hashable, Sendable {
    case action(ConfirmationRequest)
    case newApp(ConnectingApp)
    case resume

    /// Each kind has its own places in the queue, so connecting apps cannot crowd out seats.
    enum Kind: Hashable { case action, newApp, resume }

    var kind: Kind {
        switch self {
        case .action: .action
        case .newApp: .newApp
        case .resume: .resume
        }
    }
}

enum PromptChoice: Hashable, Sendable { case approve, deny }

/// What changes about a prompt while it is on screen.
struct PromptState: Equatable {
    /// By now a click counts; see `PromptCenter.settleTime`.
    var isSettled = false
    /// How many clicks on a button that was ready did not count.
    var refusedClicks = 0
    var isClickRefused: Bool { refusedClicks > 0 }
    /// Requests that wait behind this one.
    var waiting = 0
}

@MainActor
protocol PromptSurface: AnyObject {
    /// Shows it in the state `PromptState()`.
    func show(_ subject: PromptSubject, id: UInt64)
    func update(_ state: PromptState)
    func hide()
}

/// Asks the human, one question at a time. Only clicks that `HardwareInputPolicy` accepts, on a
/// button of the prompt that is on screen, answer; everything else that ends a prompt denies.
@MainActor
public final class PromptCenter: ConfirmationPrompt {
    static let limits: [PromptSubject.Kind: Int] = [.action: EngineLimits.maxSeats, .newApp: 4, .resume: 1]
    /// A click this soon after a prompt appears or moves was aimed at what was there before.
    static let settleTime: TimeInterval = 0.5
    /// Nothing is on screen for this long between two prompts, so nobody takes the second for the first.
    static let pause = Duration.milliseconds(350)
    /// With less time than this left nobody can read and answer a prompt.
    static let minimumAnswerTime = Duration.seconds(5)

    private struct Pending {
        let id: UInt64
        let subject: PromptSubject
        let continuation: CheckedContinuation<PromptAnswer, Never>
        /// When the caller stops waiting for the answer; nil when it does not.
        let answerBy: Moment?
    }

    private struct Press {
        let prompt: UInt64
        let choice: PromptChoice
        let timestamp: TimeInterval
        /// Whether this half of the click passed the policy.
        let counts: Bool
    }

    private struct Shown {
        let id: UInt64
        var since: TimeInterval
        /// Ends the prompt without an answer.
        let timeout: UInt64
        /// Ends the time in which no click counts.
        var settling: UInt64
    }

    private let clock: any EngineClock
    private let timeout: Duration
    private let engineTimeout: Duration
    private let policy: HardwareInputPolicy
    private let surface: any PromptSurface
    private var pending: [Pending] = []
    private var shown: Shown?
    private var state = PromptState() { didSet { if state != oldValue { surface.update(state) } } }
    private(set) var isPausing = false
    /// No prompt appears before this moment.
    private var gapEnd: Moment?
    private var press: Press?
    private var nextID: UInt64 = 0
    private var isClosed = false
    private var pace = ConnectionPace()
    /// The last stop that ended the open requests.
    private var stop: Task<Void, Never>?
    /// The engine hears only that an action was not approved, so whether anybody answered is kept here, by slot.
    private var unanswered: [Int: SeatID] = [:]
    /// A request was opened or ended. The engine has no event for an action that starts to wait.
    var onChange: (@MainActor () -> Void)?
    /// Runs before a click ends a prompt. Agents may have been stopped without news of it so far, and whoever
    /// finds that out here ends the open requests, so the click no longer answers any.
    var beforeAnswer: (@MainActor () -> Void)?
    /// Timers that have not ended yet. A cancelled one stays until its task is really over.
    private(set) var timers: [UInt64: Task<Void, Never>] = [:]
    private var nextTimer: UInt64 = 0

    /// `timeout` counts from the moment a prompt is shown. `engineTimeout` is the engine's
    /// `confirmationTimeout` and counts from the moment it asks.
    init(
        clock: any EngineClock, timeout: Duration, engineTimeout: Duration, policy: HardwareInputPolicy,
        surface: any PromptSurface
    ) {
        self.clock = clock
        self.timeout = timeout
        self.engineTimeout = engineTimeout
        self.policy = policy
        self.surface = surface
    }

    public func ask(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        let answer = await answer(.action(request))
        unanswered[request.seat.slot] = answer == .unanswered ? request.seat : nil
        // A stop ends the prompt before it arrives at the engine. An answer that overtook it would be
        // told to the agent as a denial.
        if answer == .unanswered { await stop?.value }
        return answer == .approved ? .approved : .denied
    }

    /// `limit` is how long the caller waits, counted from now. The prompt states that the answer
    /// lasts until the app quits, covers updates of a signed program and covers what it starts.
    public func askToConnect(_ app: ConnectingApp, within limit: Duration) async -> PromptAnswer {
        await answer(.newApp(app), within: limit)
    }

    var openRequests: Int { pending.count }

    var heldBack: [ConnectionPace.Held] { pace.heldBack(at: clock.now, queueIsFull: isFull(.newApp)) }

    /// The human wants to see the next request of this program, whatever it waits for.
    func choose(_ app: ConnectingApp) {
        pace.choose(app, at: clock.now)
        onChange?()
    }

    private func isFull(_ kind: PromptSubject.Kind) -> Bool {
        pending.count { $0.subject.kind == kind } >= Self.limits[kind, default: 0]
    }

    /// Seats with an action that waits for an answer, on screen or queued.
    var waitingSeats: Set<SeatID> {
        Set(pending.compactMap { if case .action(let request) = $0.subject { request.seat } else { nil } })
    }

    /// Seats whose last question nobody answered.
    var unansweredSeats: Set<SeatID> { Set(unanswered.values) }

    func answer(_ subject: PromptSubject, within limit: Duration? = nil) async -> PromptAnswer {
        guard !isClosed, !Task.isCancelled else { return .unanswered }
        var isChosen = false
        if case .newApp(let app) = subject {
            isChosen = pace.isChosen(app, at: clock.now)
            guard isChosen || (!isFull(.newApp) && pace.allows(app, at: clock.now)) else {
                pace.hold(app, at: clock.now, queueIsFull: isFull(.newApp))
                return .onHold
            }
        } else if isFull(subject.kind) {
            return .unanswered
        }
        nextID += 1
        let id = nextID
        let answerBy = (subject.kind == .action ? engineTimeout : limit).map { clock.now + $0 }
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // The human chose this program just now and expects its prompt next.
                pending.insert(
                    Pending(id: id, subject: subject, continuation: continuation, answerBy: answerBy),
                    at: isChosen ? 0 : pending.count
                )
                showNext()
                countWaiting()
                onChange?()
            }
        } onCancel: {
            // Runs after the request was added: nothing above gives up the main actor.
            Task { @MainActor in self.settle(id, .unanswered) }
        }
        // A click can win the race against a cancellation that already happened.
        return Task.isCancelled ? .unanswered : answer
    }

    /// `stop` is the stop on its way to the engine that is the reason, if there is one.
    func cancelAll(for stop: Task<Void, Never>? = nil) {
        if let stop { self.stop = stop }
        // The one on screen goes last, so none of the others flashes up in between.
        while let next = pending.first(where: { $0.id != shown?.id }) ?? pending.first { settle(next.id, .unanswered) }
    }

    /// Ends every open request and refuses all later ones.
    func close() {
        isClosed = true
        cancelAll()
    }

    /// The prompt changed its place or size, so what is under the pointer is new again.
    func promptMoved() {
        guard let shown else { return }
        timers[shown.settling]?.cancel()
        self.shown?.since = policy.uptime()
        self.shown?.settling = startSettling()
        press = nil
    }

    func mouseDown(_ choice: PromptChoice, prompt: UInt64, input: InputFacts) {
        press = nil
        // A click time in the future would shorten the settle time.
        guard let shown, shown.id == prompt, min(input.timestamp, policy.uptime()) - shown.since >= Self.settleTime else { return }
        press = Press(prompt: prompt, choice: choice, timestamp: input.timestamp, counts: policy.accepts(input, .down))
    }

    /// `choice` is nil when the button was released outside the control it was pressed on.
    func mouseUp(_ choice: PromptChoice?, prompt: UInt64, input: InputFacts) {
        defer { press = nil }
        guard let press, press.choice == choice, press.prompt == prompt, shown?.id == prompt else { return }
        guard press.counts, input.timestamp >= press.timestamp, policy.accepts(input, .up) else {
            state.refusedClicks += 1
            return
        }
        beforeAnswer?()
        settle(prompt, press.choice == .approve ? .approved : .denied)
    }

    private func settle(_ id: UInt64, _ answer: PromptAnswer) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let request = pending.remove(at: index)
        if let shown, shown.id == id {
            for timer in [shown.timeout, shown.settling] { timers[timer]?.cancel() }
            // The only place where a question on screen ends, so no way to end it can avoid the bound.
            if case .newApp(let app) = request.subject { pace.ended(app, approved: answer == .approved, at: clock.now) }
            self.shown = nil
            surface.hide()
            gapEnd = clock.now + Self.pause
            showNext()
        }
        countWaiting()
        request.continuation.resume(returning: answer)
        onChange?()
    }

    private func countWaiting() {
        if shown != nil { state.waiting = pending.count - 1 }
    }

    private func startPause(until end: Moment) {
        isPausing = true
        startTimer(until: end) { [weak self] in
            self?.isPausing = false
            self?.gapEnd = nil
            self?.showNext()
        }
    }

    private func startSettling() -> UInt64 {
        state.isSettled = false
        return startTimer(until: clock.now + .seconds(Self.settleTime)) { [weak self] in self?.state.isSettled = true }
    }

    /// Requests from seats and the human's own resume come before connecting apps. One that can no
    /// longer be answered in time, or whose program must pause by now, ends here without being shown.
    private func showNext() {
        while shown == nil, !isPausing {
            guard let next = pending.first(where: { $0.subject.kind != .newApp }) ?? pending.first else { return }
            let now = clock.now
            if case .newApp(let app) = next.subject, !pace.allows(app, at: now) {
                pace.hold(app, at: now, queueIsFull: isFull(.newApp))
                settle(next.id, .onHold)
                continue
            }
            if let answerBy = next.answerBy, answerBy < now + Self.minimumAnswerTime {
                settle(next.id, .unanswered)
                continue
            }
            // Also for a request that came only after the last answer.
            if let gapEnd, now < gapEnd { return startPause(until: gapEnd) }
            let end = min(now + timeout, next.answerBy ?? now + timeout)
            surface.show(next.subject, id: next.id)
            state = PromptState()
            shown = Shown(
                id: next.id, since: policy.uptime(), timeout: startTimer(until: end) { [weak self] in self?.settle(next.id, .unanswered) },
                settling: startSettling()
            )
            countWaiting()
        }
    }

    @discardableResult
    private func startTimer(until deadline: Moment, _ action: @escaping @MainActor () -> Void) -> UInt64 {
        nextTimer += 1
        let id = nextTimer
        timers[id] = Task { [clock] in
            if (try? await clock.sleep(until: deadline)) != nil { action() }
            timers[id] = nil
        }
        return id
    }
}
