import Foundation
import SeatCore
import SeatEngine

/// A program that wants to connect agents, as found from its process and not from what it says.
public struct ConnectingApp: Hashable, Sendable {
    public let name: String?
    public let bundleIdentifier: String?
    public let path: String?

    public init(name: String?, bundleIdentifier: String?, path: String?) {
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.path = path
    }
}

public enum PromptAnswer: Hashable, Sendable {
    case approved
    /// The human clicked "Deny".
    case denied
    /// Nobody answered: timeout, cancellation, "stop all" or too many open requests. Treat it as
    /// a denial, but do not remember it as the human's decision.
    case unanswered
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

/// Asks the human, one question at a time. Only device clicks on a button of the prompt that is
/// on screen answer; everything else that ends a prompt denies.
@MainActor
public final class PromptCenter: ConfirmationPrompt {
    static let limits: [PromptSubject.Kind: Int] = [.action: EngineLimits.maxSeats, .newApp: 4, .resume: 1]
    /// A click this soon after a prompt appears was aimed at what was there before.
    static let settleTime: TimeInterval = 0.5

    private struct Pending {
        let id: UInt64
        let subject: PromptSubject
        let continuation: CheckedContinuation<PromptAnswer, Never>
        let timeout: Task<Void, Never>
    }

    private struct Press {
        let prompt: UInt64
        let choice: PromptChoice
        let timestamp: TimeInterval
    }

    private let clock: any EngineClock
    private let timeout: Duration
    private let policy: HardwareInputPolicy
    private let surface: any PromptSurface
    private var pending: [Pending] = []
    private var shown: (id: UInt64, since: TimeInterval)?
    private var press: Press?
    private var nextID: UInt64 = 0

    init(clock: any EngineClock, timeout: Duration, policy: HardwareInputPolicy, surface: any PromptSurface) {
        self.clock = clock
        self.timeout = timeout
        self.policy = policy
        self.surface = surface
    }

    public func ask(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        await answer(.action(request)) == .approved ? .approved : .denied
    }

    public func askToConnect(_ app: ConnectingApp) async -> PromptAnswer { await answer(.newApp(app)) }

    var liveTimers: Int { pending.count }

    func answer(_ subject: PromptSubject) async -> PromptAnswer {
        let open = pending.count { $0.subject.kind == subject.kind }
        guard !Task.isCancelled, open < Self.limits[subject.kind, default: 0] else { return .unanswered }
        nextID += 1
        let id = nextID
        let deadline = clock.now + timeout
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timer = Task { [clock] in
                    guard (try? await clock.sleep(until: deadline)) != nil else { return }
                    settle(id, .unanswered)
                }
                pending.append(Pending(id: id, subject: subject, continuation: continuation, timeout: timer))
                showNext()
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

    func mouseDown(_ choice: PromptChoice, prompt: UInt64, input: InputFacts) {
        press = nil
        guard let shown, shown.id == prompt, policy.accepts(input),
              min(input.timestamp, policy.uptime()) - shown.since >= Self.settleTime
        else { return }
        press = Press(prompt: prompt, choice: choice, timestamp: input.timestamp)
    }

    /// `choice` is nil when the button was released outside the control it was pressed on.
    func mouseUp(_ choice: PromptChoice?, prompt: UInt64, input: InputFacts) {
        defer { press = nil }
        guard let press, press.choice == choice, press.prompt == prompt,
              input.timestamp >= press.timestamp, policy.accepts(input)
        else { return }
        settle(prompt, press.choice == .approve ? .approved : .denied)
    }

    private func settle(_ id: UInt64, _ answer: PromptAnswer) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let request = pending.remove(at: index)
        request.timeout.cancel()
        if shown?.id == id {
            shown = nil
            showNext()
        }
        request.continuation.resume(returning: answer)
    }

    /// Requests from seats and the human's own resume come before connecting apps.
    private func showNext() {
        guard shown == nil else { return }
        guard let next = pending.first(where: { $0.subject.kind != .newApp }) ?? pending.first else {
            surface.hide()
            return
        }
        shown = (next.id, policy.uptime())
        surface.show(next.subject, id: next.id)
    }
}
