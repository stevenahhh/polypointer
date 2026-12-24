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
    /// A click on "Deny" that `HardwareInputPolicy` accepted.
    case denied
    /// Nobody answered: timeout, cancellation, "stop all", shutdown or too many open requests.
    /// Treat it as a denial, but do not remember it as the human's decision.
    case unanswered
    /// The human was not asked, because the program must wait before it may ask again. Do not
    /// remember it either.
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

@MainActor
protocol PromptSurface: AnyObject {
    func show(_ subject: PromptSubject, id: UInt64)
    func hide()
}

/// Asks the human, one question at a time. Only clicks that `HardwareInputPolicy` accepts, on a
/// button of the prompt that is on screen, answer; everything else that ends a prompt denies.
@MainActor
public final class PromptCenter: ConfirmationPrompt {
    static let limits: [PromptSubject.Kind: Int] = [.action: EngineLimits.maxSeats, .newApp: 4, .resume: 1]
    /// A click this soon after a prompt appears or moves was aimed at what was there before.
    static let settleTime: TimeInterval = 0.5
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
    }

    private let clock: any EngineClock
    private let timeout: Duration
    private let engineTimeout: Duration
    private let policy: HardwareInputPolicy
    private let surface: any PromptSurface
    private var pending: [Pending] = []
    private var shown: (id: UInt64, since: TimeInterval)?
    private var press: Press?
    private var nextID: UInt64 = 0
    private var isClosed = false
    private var pace = ConnectionPace()
    /// A request was opened or ended. The engine has no event for an action that starts to wait.
    var onChange: (@MainActor () -> Void)?
    /// Timers that have not ended yet. A cancelled one stays until its task is really over.
    private(set) var timers: [UInt64: Task<Void, Never>] = [:]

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
        await answer(.action(request)) == .approved ? .approved : .denied
    }

    /// `limit` is how long the caller waits, counted from now. The prompt states that the answer
    /// lasts until the app quits, covers updates of a signed program and covers what it starts.
    public func askToConnect(_ app: ConnectingApp, within limit: Duration) async -> PromptAnswer {
        await answer(.newApp(app), within: limit)
    }

    var openRequests: Int { pending.count }

    /// Programs that asked during a pause that still lasts, the latest first.
    var heldBack: [ConnectingApp] { pace.heldBack(at: clock.now) }

    /// The human wants to see the next request of this program, whatever pause it is in.
    func letNextThrough(_ app: ConnectingApp) {
        pace.letNextThrough(app)
        onChange?()
    }

    /// Seats with an action that waits for an answer, on screen or queued.
    var waitingSeats: Set<SeatID> {
        Set(pending.compactMap { if case .action(let request) = $0.subject { request.seat } else { nil } })
    }

    func answer(_ subject: PromptSubject, within limit: Duration? = nil) async -> PromptAnswer {
        let open = pending.count { $0.subject.kind == subject.kind }
        guard !isClosed, !Task.isCancelled, open < Self.limits[subject.kind, default: 0] else { return .unanswered }
        if case .newApp(let app) = subject, !pace.allows(app, at: clock.now) {
            pace.hold(app)
            return .onHold
        }
        nextID += 1
        let id = nextID
        let answerBy = (subject.kind == .action ? engineTimeout : limit).map { clock.now + $0 }
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending.append(Pending(id: id, subject: subject, continuation: continuation, answerBy: answerBy))
                showNext()
                onChange?()
            }
        } onCancel: {
            // Runs after the request was added: nothing above gives up the main actor.
            Task { @MainActor in self.settle(id, .unanswered) }
        }
        // A click can win the race against a cancellation that already happened.
        return Task.isCancelled ? .unanswered : answer
    }

    func cancelAll() {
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
        shown?.since = policy.uptime()
        press = nil
    }

    func mouseDown(_ choice: PromptChoice, prompt: UInt64, input: InputFacts) {
        press = nil
        // A click time in the future would shorten the settle time.
        guard let shown, shown.id == prompt, policy.accepts(input, .down),
              min(input.timestamp, policy.uptime()) - shown.since >= Self.settleTime
        else { return }
        press = Press(prompt: prompt, choice: choice, timestamp: input.timestamp)
    }

    /// `choice` is nil when the button was released outside the control it was pressed on.
    func mouseUp(_ choice: PromptChoice?, prompt: UInt64, input: InputFacts) {
        defer { press = nil }
        guard let press, press.choice == choice, press.prompt == prompt,
              input.timestamp >= press.timestamp, policy.accepts(input, .up)
        else { return }
        settle(prompt, press.choice == .approve ? .approved : .denied)
    }

    private func settle(_ id: UInt64, _ answer: PromptAnswer) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let request = pending.remove(at: index)
        timers[id]?.cancel()
        if shown?.id == id {
            // The only place where a question on screen ends, so no way to end it can avoid the bound.
            if case .newApp(let app) = request.subject { pace.ended(app, approved: answer == .approved, at: clock.now) }
            shown = nil
            showNext()
        }
        request.continuation.resume(returning: answer)
        onChange?()
    }

    /// Requests from seats and the human's own resume come before connecting apps. One that can no
    /// longer be answered in time, or whose program must pause by now, ends here without being shown.
    private func showNext() {
        while shown == nil {
            guard let next = pending.first(where: { $0.subject.kind != .newApp }) ?? pending.first else {
                surface.hide()
                return
            }
            let now = clock.now
            if case .newApp(let app) = next.subject, !pace.allows(app, at: now) {
                pace.hold(app)
                settle(next.id, .onHold)
                continue
            }
            if let answerBy = next.answerBy, answerBy < now + Self.minimumAnswerTime {
                settle(next.id, .unanswered)
                continue
            }
            shown = (next.id, policy.uptime())
            startTimer(next.id, until: min(now + timeout, next.answerBy ?? now + timeout))
            surface.show(next.subject, id: next.id)
        }
    }

    private func startTimer(_ id: UInt64, until deadline: Moment) {
        timers[id] = Task { [clock] in
            if (try? await clock.sleep(until: deadline)) != nil { settle(id, .unanswered) }
            timers[id] = nil
        }
    }
}
