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
    /// The window has no bundle identifier, so it cannot be checked against the deny list.
    case unidentifiedApp
    /// A closed seat's input in this window could not be confirmed released.
    case inputNotReleased
}

public enum SeatClosure: Hashable, Sendable {
    /// `unreleased` names backends whose `releaseAll` did not return within the release
    /// timeout; the window then stays out of leasing until it closes.
    case closed(unreleased: Set<BackendKind>)
    case alreadyClosed
}

/// The host app's handle. Only it can stop every seat and resume them; hand `engine` to the
/// MCP host and keep this object in the app.
public final class SeatHost: Sendable {
    public let engine: SeatEngine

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
        engine = SeatEngine(
            backends: backends, humanFocus: humanFocus, denyList: denyList, clock: clock,
            classifier: classifier, gate: gate, guardPolicy: guardPolicy, limits: limits
        )
    }

    /// Ends every action in flight and starts no new one until `resume`.
    public func stopAll() async { await engine.stopAll() }

    public func resume() async { await engine.resume() }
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
    private var quarantined: [WindowRef: Set<BackendKind>] = [:]
    private var latched = false
    private var nextSerial: UInt64 = 0
    private var nextActionID: UInt64 = 0

    init(
        backends: [any InputBackend], humanFocus: any HumanFocusSource, denyList: LeaseDenyList,
        clock: any EngineClock, classifier: any RiskClassifier, gate: any ConfirmationGate,
        guardPolicy: any GuardPolicy, limits: EngineLimits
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

    public var isStopped: Bool { latched }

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

    /// Releases every backend's held input exactly once, even when the caller is cancelled.
    /// The window stays leased to the closing seat until the release returns or is given up at
    /// `releaseTimeout`; a window whose input was not released stays out of leasing until it closes.
    @discardableResult
    public func closeSeat(_ id: SeatID) async -> SeatClosure {
        guard let seat = seats.removeValue(forKey: id) else { return .alreadyClosed }
        seat.action?.interrupt(.seatClosed)
        seat.action?.validity.revoke()
        hub.emit(.closed(id))
        let unreleased = await release(Array(backends.keys), seat: id)
        if let window = seat.lease, leaseHolders[window] == id {
            leaseHolders[window] = nil
            if !unreleased.isEmpty {
                quarantined[window] = unreleased
                hub.emit(.inputStuck(window, unreleased: unreleased))
            }
        }
        return .closed(unreleased: unreleased)
    }

    public func lease(_ candidate: LeaseCandidate, for id: SeatID) throws(LeaseError) {
        if Task.isCancelled { throw .cancelled }
        guard var seat = seats[id] else { throw .unknownSeat }
        guard seat.action == nil else { throw .seatBusy }
        guard let bundleIdentifier = candidate.bundleIdentifier else { throw .unidentifiedApp }
        guard !denyList.denies(bundleIdentifier) else { throw .denied }
        guard quarantined[candidate.window] == nil else { throw .inputNotReleased }
        if let holder = leaseHolders[candidate.window], holder != id { throw .heldByAnotherSeat }
        if let previous = seat.lease { leaseHolders[previous] = nil }
        seat.lease = candidate.window
        seats[id] = seat
        leaseHolders[candidate.window] = id
        hub.emit(.leased(id, candidate.window))
    }

    public func leasedWindow(for id: SeatID) -> WindowRef? { seats[id]?.lease }

    /// The window catalog reports a closed window: its lease ends, the action in flight on it
    /// stops, and a quarantine on it is lifted.
    public func windowClosed(_ window: WindowRef) {
        quarantined[window] = nil
        guard let holder = leaseHolders.removeValue(forKey: window), var seat = seats[holder] else { return }
        seat.lease = nil
        seats[holder] = seat
        seat.action?.interrupt(.windowClosed)
        hub.emit(.leased(holder, nil))
    }

    func stopAll() {
        latched = true
        let epoch = stopEpoch.advance()
        hub.emit(.stopped(epoch: epoch))
        for seat in seats.values { seat.action?.interrupt(.humanStop) }
    }

    func resume() {
        guard latched else { return }
        latched = false
        hub.emit(.resumed)
    }

    public func perform(_ intent: Intent, seat id: SeatID, declaredRisk: RiskLevel = .safe) async -> ActionReceipt {
        guard !latched else { return receipt(id, intent, .stopped(.humanStop, eventsPosted: 0)) }
        guard var seat = seats[id], let window = seat.lease else {
            return receipt(id, intent, .refused(.leaseLost))
        }
        guard seat.action == nil else { return receipt(id, intent, .refused(.busy)) }
        nextActionID += 1
        let validity = ActionValidity(
            stop: stopEpoch, epoch: stopEpoch.current, clock: clock, focus: humanFocus, window: window
        )
        let action = LiveAction(id: nextActionID, validity: validity)
        seat.action = action
        seats[id] = seat

        let result = await run(intent, seat: id, window: window, declaredRisk: declaredRisk, action: action)

        validity.revoke()
        if seats[id]?.action === action { seats[id]?.action = nil }
        hub.emit(.finished(result))
        return result
    }

    private func run(
        _ intent: Intent, seat: SeatID, window: WindowRef, declaredRisk: RiskLevel, action: LiveAction
    ) async -> ActionReceipt {
        var context = freshContext(seat: seat, window: window)
        func finish(
            _ outcome: ActionReceipt.Outcome, _ backend: BackendKind? = nil,
            report: HumanGuard.Report? = nil, unreleased: Set<BackendKind> = []
        ) -> ActionReceipt {
            receipt(seat, intent, outcome, backend: backend, proximity: context.proximity,
                    guardReport: report, unreleased: unreleased)
        }
        func stopped(_ cause: StopCause, _ backend: BackendKind? = nil, unreleased: Set<BackendKind> = []) -> ActionReceipt {
            finish(.stopped(cause, eventsPosted: action.validity.eventsPosted), backend, unreleased: unreleased)
        }
        guard context.proximity != .sameWindow else { return finish(.refused(.wouldDivertHumanInput)) }

        let assessed: RiskAssessment
        switch await classify(intent, context: context, action: action) {
        case .value(let assessment): assessed = assessment
        case .deadline: assessed = RiskAssessment(level: .unclassified)
        case .interrupted(let cause): return stopped(cause)
        }
        let level = max(assessed.level, declaredRisk)
        if level > .safe {
            switch await confirm(.risk(level), label: assessed.label, intent: intent, context: context, action: action) {
            case .approved: break
            case .denied: return finish(.denied(.risk(level)))
            case .interrupted(let cause): return stopped(cause)
            }
            switch await classify(intent, context: context, action: action) {
            case .value(let again) where again == assessed: break
            case .value, .deadline: return finish(.refused(.staleElement))
            case .interrupted(let cause): return stopped(cause)
            }
        }

        var refusal: Refusal?
        for kind in Self.backendOrder(for: intent) {
            guard let backend = backends[kind] else { continue }
            context = freshContext(seat: seat, window: window)
            guard context.proximity != .sameWindow else { return finish(.refused(.wouldDivertHumanInput)) }
            guard let offer = backend.offer(intent, context: context) else { continue }
            guard let plan = guardPolicy.plan(for: offer, context: context) else {
                refusal = refusal ?? (offer.disturbances.contains(.systemCursor) ? .needsPointerTakeover : .wouldDivertHumanInput)
                continue
            }
            if plan == .takeOverPointer {
                switch await confirm(.pointerTakeover, label: assessed.label, intent: intent, context: context, action: action) {
                case .approved: break
                case .denied:
                    refusal = refusal ?? .needsPointerTakeover
                    continue
                case .interrupted(let cause): return stopped(cause)
                }
                guard freshContext(seat: seat, window: window) == context else {
                    refusal = refusal ?? .wouldDivertHumanInput
                    continue
                }
            }
            if let cause = action.interrupted { return stopped(cause) }
            guard !latched, stopEpoch.current == action.validity.epoch else { return stopped(.humanStop) }

            // No await between the fresh focus check above and minting the permit.
            action.backend = kind
            hub.emit(.acting(seat, window, intent.kind, intent.target, kind))
            let deadline = clock.now + limits.actionTimeout
            let validity = action.validity
            let raced = await bounded(action, until: deadline) { () -> Result<Delivery, ActionError> in
                let permit = ActionPermit(
                    seat: seat, window: window, guardPlan: plan, epoch: validity.epoch, deadline: deadline,
                    validity: validity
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
                case .verified(let seen): return finish(.done(seen), kind, report: delivery.guardReport)
                case .unverified(let seen): return finish(.uncertain(seen), kind, report: delivery.guardReport)
                }
            case .value(.failure(.notDispatched(let reason))):
                action.backend = nil
                refusal = refusal ?? Self.refusal(for: reason)
                continue
            case .value(.failure(.dispatchedUnverified(let seen))):
                return finish(.uncertain(seen), kind, unreleased: await releaseHeld(kind, seat: seat, action: action))
            case .value(.failure(.deadline)):
                let unreleased = await releaseHeld(kind, seat: seat, action: action)
                return finish(.uncertain(Observation("permit deadline passed during dispatch")), kind, unreleased: unreleased)
            case .value(.failure(.stopped)):
                let cause = action.interrupted ?? (validity.focusLost ? .humanTookFocus : .humanStop)
                return stopped(cause, kind, unreleased: await releaseHeld(kind, seat: seat, action: action))
            case .deadline:
                let unreleased = await releaseHeld(kind, seat: seat, action: action)
                return finish(.uncertain(Observation("backend did not return before the deadline")), kind, unreleased: unreleased)
            case .interrupted(.seatClosed):
                return stopped(.seatClosed, kind)
            case .interrupted(let cause):
                return stopped(cause, kind, unreleased: await releaseHeld(kind, seat: seat, action: action))
            }
        }
        return finish(.refused(refusal ?? .noBackend))
    }

    private func freshContext(seat: SeatID, window: WindowRef) -> OfferContext {
        OfferContext(seat: seat, window: window, proximity: Proximity(target: window, humanKeyWindow: humanFocus.humanKeyWindow))
    }

    /// Ends the permit, then releases what this action's backend may still hold. Closing seats
    /// release on their own; this covers every other way an action ends after dispatch.
    private func releaseHeld(_ kind: BackendKind, seat: SeatID, action: LiveAction) async -> Set<BackendKind> {
        action.validity.revoke()
        return await release([kind], seat: seat)
    }

    private func classify(_ intent: Intent, context: OfferContext, action: LiveAction) async -> Raced<RiskAssessment> {
        await bounded(action, until: clock.now + limits.actionTimeout) { [classifier] in
            await classifier.classify(intent, context: context)
        }
    }

    private enum Confirmation { case approved, denied, interrupted(StopCause) }

    private func confirm(
        _ reason: ConfirmationReason, label: String?, intent: Intent, context: OfferContext, action: LiveAction
    ) async -> Confirmation {
        let request = ConfirmationRequest(
            seat: context.seat, window: context.window, intent: intent.kind, reason: reason, label: label
        )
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
        proximity: Proximity? = nil, guardReport: HumanGuard.Report? = nil, unreleased: Set<BackendKind> = []
    ) -> ActionReceipt {
        ActionReceipt(
            seat: seat, intent: intent.kind, outcome: outcome, backend: backend,
            proximity: proximity, guardReport: guardReport, unreleased: unreleased
        )
    }

    private enum Raced<T: Sendable>: Sendable {
        case value(T)
        case deadline
        case interrupted(StopCause)
    }

    /// Runs `operation` off the actor and returns whichever comes first: its value, the
    /// deadline on the injected clock, or an interruption (stop, close, window closed, caller
    /// cancellation). A late value is dropped; the operation's task is cancelled.
    private func bounded<T: Sendable>(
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

    /// Calls `releaseAll` on the named backends in a task the caller cannot cancel, and
    /// returns the backends that did not finish within `releaseTimeout`.
    private func release(_ kinds: [BackendKind], seat: SeatID) async -> Set<BackendKind> {
        let targets = kinds.compactMap { backends[$0] }
        guard !targets.isEmpty else { return [] }
        let clock = self.clock
        let deadline = clock.now + limits.releaseTimeout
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
    let validity: ActionValidity
    var backend: BackendKind?
    var interrupted: StopCause?
    var onInterrupt: (@Sendable (StopCause) -> Void)?

    init(id: UInt64, validity: ActionValidity) {
        self.id = id
        self.validity = validity
    }

    /// Seals the permit before anything reads its event count, so the receipt reports exactly
    /// the events authorized before the interruption.
    func interrupt(_ cause: StopCause) {
        validity.seal(cause == .humanStop ? .stopped : .deadline)
        if interrupted == nil { interrupted = cause }
        onInterrupt?(cause)
    }
}
