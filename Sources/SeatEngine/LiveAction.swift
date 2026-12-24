import SeatCore

/// Actor-confined state of the one action a seat may run.
final class LiveAction {
    let intent: IntentKind
    let validity: ActionValidity
    var interrupted: StopCause?
    /// Its window closed while it ran, so its input there is released only after the window left the seat.
    var lostWindow = false
    var onInterrupt: (@Sendable (StopCause) -> Void)?
    /// Settled when the action has released its input and left the seat; it has one waiter at most.
    let ended = Arbiter<Void>()

    init(intent: IntentKind, validity: ActionValidity) {
        self.intent = intent
        self.validity = validity
    }

    /// Seals the permit first: no event is authorized after an interruption, and the receipt's
    /// event count is final when it is read.
    func interrupt(_ cause: StopCause) {
        validity.seal(cause.isForEveryone ? .stopped : .deadline)
        if interrupted == nil { interrupted = cause }
        onInterrupt?(cause)
    }
}

extension SeatEngine {
    enum Raced<T: Sendable>: Sendable {
        case value(T)
        case deadline
        case interrupted(StopCause)
    }

    /// Runs `operation` off the actor and returns whichever comes first: its value, the
    /// deadline on the injected clock, or an interruption (stop, close, window closed, caller
    /// cancellation). A late value is dropped; the operation's task is cancelled.
    func bounded<T: Sendable>(
        _ action: LiveAction, until deadline: Moment, _ operation: @escaping @Sendable () async -> T
    ) async -> Raced<T> {
        if let cause = action.interrupted { return .interrupted(cause) }
        if Task.isCancelled {
            action.interrupt(.cancelled)
            return .interrupted(.cancelled)
        }
        let arbiter = Arbiter<Raced<T>>()
        action.onInterrupt = { arbiter.settle(.interrupted($0)) }
        let clock = self.clock
        let work = Task.detached { arbiter.settle(.value(await operation())) }
        let timer = Task.detached {
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            arbiter.settle(.deadline)
        }
        let result = await withTaskCancellationHandler {
            await arbiter.wait()
        } onCancel: {
            arbiter.settle(.interrupted(.cancelled))
        }
        action.onInterrupt = nil
        if case .interrupted(let cause) = result { action.interrupt(cause) }
        work.cancel()
        timer.cancel()
        return result
    }
}
