@_spi(PermitMint) import SeatCore

public struct EngineLimits: Sendable {
    public static let maxSeats = 4

    public var actionTimeout: Duration
    public var confirmationTimeout: Duration
    public var releaseTimeout: Duration

    public init(
        actionTimeout: Duration = .seconds(10),
        confirmationTimeout: Duration = .seconds(60),
        releaseTimeout: Duration = .seconds(2)
    ) {
        self.actionTimeout = actionTimeout
        self.confirmationTimeout = confirmationTimeout
        self.releaseTimeout = releaseTimeout
    }
}

/// A window offered for lease, as described by the window catalog (never by the agent).
public struct LeaseCandidate: Hashable, Sendable {
    public let window: WindowRef
    public let bundleIdentifier: String?

    public init(window: WindowRef, bundleIdentifier: String?) {
        self.window = window
        self.bundleIdentifier = bundleIdentifier
    }
}

public enum SeatError: Error, Hashable, Sendable {
    case limitReached
}

public enum LeaseError: Error, Hashable, Sendable {
    case unknownSeat, seatBusy, denied, heldByAnotherSeat, cancelled
}

public enum SeatClosure: Hashable, Sendable {
    /// `unreleased` names backends whose `releaseAll` did not return within the release timeout.
    case closed(unreleased: Set<BackendKind>)
    case alreadyClosed
}

public actor SeatEngine: CursorStream {
    private let backends: [BackendKind: any InputBackend]
    private let humanFocus: any HumanFocusSource
    private let clock: any EngineClock
    private let denyList: LeaseDenyList
    private let classifier: any RiskClassifier
    private let gate: any ConfirmationGate
    private let guardPolicy: any GuardPolicy
    private let limits: EngineLimits
    private let stopEpoch = StopEpoch()
    private let hub = CursorHub()

    private var seats: [SeatID: Seat] = [:]
    private var leaseHolders: [WindowRef: SeatID] = [:]
    private var nextSerial: UInt64 = 0
    private var nextActionID: UInt64 = 0

    public init(
        backends: [any InputBackend],
        humanFocus: any HumanFocusSource,
        denyList: LeaseDenyList,
        clock: any EngineClock = SystemEngineClock(),
        classifier: any RiskClassifier = IntentRiskClassifier(),
        gate: any ConfirmationGate = DenyingConfirmationGate(),
        guardPolicy: any GuardPolicy = VerifyOnlyGuardPolicy(),
        limits: EngineLimits = EngineLimits()
    ) {
        self.backends = Dictionary(uniqueKeysWithValues: backends.map { ($0.kind, $0) })
        self.humanFocus = humanFocus
        self.denyList = denyList
        self.clock = clock
        self.classifier = classifier
        self.gate = gate
        self.guardPolicy = guardPolicy
        self.limits = limits
    }

    public nonisolated func cursorEvents() -> AsyncStream<CursorEvent> { hub.subscribe() }


    public func openSeat() throws(SeatError) -> SeatID {
        let used = Set(seats.keys.map(\.slot))
        guard let slot = (0..<EngineLimits.maxSeats).first(where: { !used.contains($0) }) else {
            throw .limitReached
        }
        nextSerial += 1
        let id = SeatID(slot: slot, serial: nextSerial)
        seats[id] = Seat()
        hub.emit(.opened(id))
        return id
    }

    /// Releases the lease and every backend's held input exactly once, even when the caller
    /// is cancelled; the release wait is bounded by `releaseTimeout`.
    @discardableResult
    public func closeSeat(_ id: SeatID) async -> SeatClosure {
        guard let seat = seats.removeValue(forKey: id) else { return .alreadyClosed }
        if let window = seat.lease { leaseHolders[window] = nil }
        seat.action?.interrupt(.seatClosed)
        seat.action?.revocation.revoke()
        hub.emit(.closed(id))
        let unreleased = await release(Array(backends.keys), seat: id)
        return .closed(unreleased: unreleased)
    }

    public func lease(_ candidate: LeaseCandidate, for id: SeatID) throws(LeaseError) {
        if Task.isCancelled { throw .cancelled }
        guard var seat = seats[id] else { throw .unknownSeat }
        guard seat.action == nil else { throw .seatBusy }
        guard !denyList.denies(candidate.bundleIdentifier) else { throw .denied }
        if let holder = leaseHolders[candidate.window], holder != id { throw .heldByAnotherSeat }
        if let previous = seat.lease { leaseHolders[previous] = nil }
        seat.lease = candidate.window
        seats[id] = seat
        leaseHolders[candidate.window] = id
        hub.emit(.leased(id, candidate.window))
    }

    public func leasedWindow(for id: SeatID) -> WindowRef? { seats[id]?.lease }

    /// The window catalog reports a closed window; its lease ends and later actions get `leaseLost`.
    public func windowClosed(_ window: WindowRef) {
        guard let holder = leaseHolders.removeValue(forKey: window) else { return }
        seats[holder]?.lease = nil
        hub.emit(.leased(holder, nil))
    }


    /// Advances the stop epoch first, so every live permit is invalid before anything else runs.
    public func stopAll() async {
        let epoch = stopEpoch.advance()
        hub.emit(.stopped(epoch: epoch))
        var held: [(SeatID, BackendKind)] = []
        for (id, seat) in seats {
            guard let action = seat.action else { continue }
            action.interrupt(.humanStop)
            if let backend = action.backend { held.append((id, backend)) }
        }
        for (id, backend) in held {
            _ = await release([backend], seat: id)
        }
    }


    public func perform(_ intent: Intent, seat id: SeatID, declaredRisk: RiskLevel = .safe) async -> ActionReceipt {
        guard var seat = seats[id], let window = seat.lease else {
            return receipt(id, intent, .refused(.leaseLost))
        }
        guard seat.action == nil else { return receipt(id, intent, .refused(.busy)) }
        nextActionID += 1
        let action = LiveAction(id: nextActionID, epoch: stopEpoch.current)
        seat.action = action
        seats[id] = seat

        let result = await run(intent, seat: id, window: window, declaredRisk: declaredRisk, action: action)

        action.revocation.revoke()
        if seats[id]?.action === action { seats[id]?.action = nil }
        hub.emit(.finished(result))
        return result
    }

    private func run(
        _ intent: Intent, seat: SeatID, window: WindowRef, declaredRisk: RiskLevel, action: LiveAction
    ) async -> ActionReceipt {
        let proximity = Proximity(target: window, humanKeyWindow: humanFocus.humanKeyWindow)
        func finish(_ outcome: ActionReceipt.Outcome, _ backend: BackendKind? = nil,
                    _ report: HumanGuard.Report? = nil) -> ActionReceipt {
            receipt(seat, intent, outcome, backend: backend, proximity: proximity, guardReport: report)
        }
        guard proximity != .sameWindow else { return finish(.refused(.wouldDivertHumanInput)) }
        let context = OfferContext(seat: seat, window: window, proximity: proximity)

        let classified = await bounded(action, until: clock.now + limits.actionTimeout) { [classifier] in
            await classifier.classify(intent, context: context)
        }
        let assessed: RiskLevel
        switch classified {
        case .value(let level): assessed = level
        case .deadline: assessed = .unclassified
        case .interrupted(let cause): return finish(.stopped(cause))
        }
        let risk = max(assessed, declaredRisk)
        if risk > .safe {
            switch await confirm(.risk(risk), intent: intent, context: context, action: action) {
            case .approved: break
            case .denied: return finish(.denied(.risk(risk)))
            case .interrupted(let cause): return finish(.stopped(cause))
            }
        }

        var refusal: Refusal?
        for kind in Self.backendOrder(for: intent) {
            guard let backend = backends[kind], let offer = backend.offer(intent, context: context) else { continue }
            guard let plan = guardPolicy.plan(for: offer, context: context) else {
                refusal = refusal ?? (offer.disturbances.contains(.systemCursor) ? .needsPointerTakeover : .wouldDivertHumanInput)
                continue
            }
            if plan == .takeOverPointer {
                switch await confirm(.pointerTakeover, intent: intent, context: context, action: action) {
                case .approved: break
                case .denied:
                    refusal = refusal ?? .needsPointerTakeover
                    continue
                case .interrupted(let cause): return finish(.stopped(cause))
                }
            }
            if let cause = action.interrupted { return finish(.stopped(cause)) }
            guard stopEpoch.current == action.epoch else { return finish(.stopped(.humanStop)) }

            action.backend = kind
            hub.emit(.acting(seat, window, intent.kind, intent.target, kind))
            let deadline = clock.now + limits.actionTimeout
            let permitParts = (stopEpoch, action.epoch, action.revocation, clock)
            let raced = await bounded(action, until: deadline) { () -> Result<Delivery, ActionError> in
                let permit = ActionPermit(
                    seat: seat, window: window, guardPlan: plan, deadline: deadline,
                    stop: permitParts.0, epoch: permitParts.1, revocation: permitParts.2, clock: permitParts.3
                )
                do throws(ActionError) {
                    return .success(try await backend.perform(intent, permit: permit))
                } catch {
                    return .failure(error)
                }
            }

            switch raced {
            case .value(.success(let delivery)):
                switch delivery.proof {
                case .verified(let seen): return finish(.done(seen), kind, delivery.guardReport)
                case .unverified(let seen): return finish(.uncertain(seen), kind, delivery.guardReport)
                }
            case .value(.failure(.notDispatched(let reason))):
                action.backend = nil
                refusal = refusal ?? Self.refusal(for: reason)
                continue
            case .value(.failure(.dispatchedUnverified(let seen))):
                return finish(.uncertain(seen), kind)
            case .value(.failure(.stopped)):
                return finish(.stopped(.humanStop), kind)
            case .value(.failure(.deadline)):
                return finish(.uncertain(Observation("permit deadline passed during dispatch")), kind)
            case .deadline:
                action.revocation.revoke()
                let unreleased = await release([kind], seat: seat)
                let note = unreleased.isEmpty ? "" : "; held input not confirmed released"
                return finish(.uncertain(Observation("backend did not return before the deadline\(note)")), kind)
            case .interrupted(let cause):
                if cause == .cancelled {
                    action.revocation.revoke()
                    _ = await release([kind], seat: seat)
                }
                return finish(.stopped(cause), kind)
            }
        }
        return finish(.refused(refusal ?? .noBackend))
    }

    private enum Confirmation { case approved, denied, interrupted(StopCause) }

    private func confirm(
        _ reason: ConfirmationReason, intent: Intent, context: OfferContext, action: LiveAction
    ) async -> Confirmation {
        let request = ConfirmationRequest(seat: context.seat, window: context.window, intent: intent.kind, reason: reason)
        let answer = await bounded(action, until: clock.now + limits.confirmationTimeout) { [gate] in
            await gate.decide(request)
        }
        switch answer {
        case .value(.approved): return .approved
        case .value(.denied), .deadline: return .denied
        case .interrupted(let cause): return .interrupted(cause)
        }
    }

    static func backendOrder(for intent: Intent) -> [BackendKind] {
        switch intent.kind {
        case .click, .hover, .pressKey, .scroll, .typeText:
            [.cdp, .accessibility, .processEvents, .pointerTakeover]
        case .html5Drag:
            [.cdp, .pointerTakeover]
        case .pointerDrag:
            [.pointerTakeover]
        }
    }

    private static func refusal(for reason: NotDispatchedReason) -> Refusal? {
        switch reason {
        case .unsupported: nil
        case .staleElement: .staleElement
        case .permissionMissing: .permissionMissing
        case .humanPresent: .humanPresent
        case .leaseLost: .leaseLost
        }
    }

    private func receipt(
        _ seat: SeatID, _ intent: Intent, _ outcome: ActionReceipt.Outcome, backend: BackendKind? = nil,
        proximity: Proximity? = nil, guardReport: HumanGuard.Report? = nil
    ) -> ActionReceipt {
        ActionReceipt(
            seat: seat, intent: intent.kind, outcome: outcome, backend: backend,
            proximity: proximity, guardReport: guardReport
        )
    }


    private enum Raced<T: Sendable>: Sendable {
        case value(T)
        case deadline
        case interrupted(StopCause)
    }

    /// Runs `operation` off the actor and returns whichever comes first: its value, the
    /// deadline on the injected clock, or an interruption (stop, close, caller cancellation).
    /// A late value is dropped; the operation's task is cancelled.
    private func bounded<T: Sendable>(
        _ action: LiveAction, until deadline: Moment, _ operation: @escaping @Sendable () async -> T
    ) async -> Raced<T> {
        if let cause = action.interrupted { return .interrupted(cause) }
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
        work.cancel()
        timer.cancel()
        return result
    }

    /// Calls `releaseAll` on the named backends in a task the caller cannot cancel, and
    /// returns the backends that did not finish within `releaseTimeout`.
    private func release(_ kinds: [BackendKind], seat: SeatID) async -> Set<BackendKind> {
        let targets = kinds.compactMap { backends[$0] }
        guard !targets.isEmpty else { return [] }
        let finished = KindSet()
        let arbiter = Arbiter<Void>()
        Task.detached {
            await withTaskGroup(of: BackendKind.self) { group in
                for backend in targets {
                    group.addTask {
                        await backend.releaseAll(seat: seat)
                        return backend.kind
                    }
                }
                for await kind in group { finished.insert(kind) }
            }
            arbiter.settle(())
        }
        let clock = self.clock
        let deadline = clock.now + limits.releaseTimeout
        let timer = Task.detached {
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            arbiter.settle(())
        }
        await arbiter.wait()
        timer.cancel()
        return Set(targets.map(\.kind)).subtracting(finished.value)
    }
}

private struct Seat {
    var lease: WindowRef?
    var action: LiveAction?
}

/// Actor-confined state of the one action a seat may run.
private final class LiveAction {
    let id: UInt64
    let epoch: UInt64
    let revocation = PermitRevocation()
    var backend: BackendKind?
    var interrupted: StopCause?
    var onInterrupt: (@Sendable (StopCause) -> Void)?

    init(id: UInt64, epoch: UInt64) {
        self.id = id
        self.epoch = epoch
    }

    func interrupt(_ cause: StopCause) {
        if interrupted == nil { interrupted = cause }
        onInterrupt?(cause)
    }
}
