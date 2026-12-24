@_spi(PermitMint) import SeatCore

public struct EngineLimits: Sendable {
    public static let maxSeats = 4
    /// Confirmation prompts one action may show before it is refused.
    public static let maxPromptsPerAction = 3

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
    /// Input in this window could not be confirmed released; it stays out of leasing until it closes.
    case inputNotReleased
}

public enum SeatClosure: Hashable, Sendable {
    /// `unreleased` names backends whose input in the seat's window was not confirmed released;
    /// the window then stays out of leasing until it closes.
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
    /// Input not confirmed released, per window. Such a window is never leased to another seat,
    /// and once it leaves its seat it stays out of leasing until the window closes.
    private var stuckInput: [WindowRef: Set<BackendKind>] = [:]
    /// The latest release task per seat; each release waits for the one before it.
    private var releaseChains: [SeatID: Task<Void, Never>] = [:]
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

    /// Ends the seat's action, releases every backend's input exactly once (even when the caller
    /// is cancelled), then lets the window go through `vacate`.
    @discardableResult
    public func closeSeat(_ id: SeatID) async -> SeatClosure {
        guard let seat = seats.removeValue(forKey: id) else { return .alreadyClosed }
        seat.action?.interrupt(.seatClosed)
        hub.emit(.closed(id))
        let unreleased = await releaseInput(seat: id, window: seat.lease, kinds: Array(backends.keys))
        let stuck = seat.lease.flatMap { stuckInput[$0] } ?? []
        if let window = seat.lease { vacate(window, from: id) }
        releaseChains[id] = nil
        return .closed(unreleased: unreleased.union(stuck))
    }

    public func lease(_ candidate: LeaseCandidate, for id: SeatID) throws(LeaseError) {
        if Task.isCancelled { throw .cancelled }
        guard let seat = seats[id] else { throw .unknownSeat }
        guard seat.action == nil else { throw .seatBusy }
        guard let bundleIdentifier = candidate.bundleIdentifier else { throw .unidentifiedApp }
        guard !denyList.denies(bundleIdentifier) else { throw .denied }
        let holder = leaseHolders[candidate.window]
        if let holder, holder != id { throw .heldByAnotherSeat }
        if holder == nil, stuckInput[candidate.window] != nil { throw .inputNotReleased }
        if let previous = seat.lease, previous != candidate.window { vacate(previous, from: id) }
        seats[id]?.lease = candidate.window
        leaseHolders[candidate.window] = id
        hub.emit(.leased(id, candidate.window))
    }

    public func leasedWindow(for id: SeatID) -> WindowRef? { seats[id]?.lease }

    /// The window catalog reports a closed window: the action in flight on it stops, its lease
    /// ends and any record of stuck input in it is dropped.
    public func windowClosed(_ window: WindowRef) {
        stuckInput[window] = nil
        guard let holder = leaseHolders[window] else { return }
        seats[holder]?.action?.interrupt(.windowClosed)
        vacate(window, from: holder)
    }

    /// The only place a window leaves a seat (lease switch, close, disconnect, window close).
    /// If input in it was not confirmed released, it stays out of leasing and the human is told.
    private func vacate(_ window: WindowRef, from id: SeatID) {
        guard leaseHolders[window] == id else { return }
        leaseHolders[window] = nil
        if let stuck = stuckInput[window] { hub.emit(.inputStuck(window, unreleased: stuck)) }
        if seats[id] != nil {
            seats[id]?.lease = nil
            hub.emit(.leased(id, nil))
        }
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
        let result: ActionReceipt
        if latched {
            result = receipt(id, intent, .stopped(.humanStop, eventsPosted: 0))
        } else if let seat = seats[id], let window = seat.lease {
            if seat.action != nil {
                result = receipt(id, intent, .refused(.busy))
            } else {
                nextActionID += 1
                let action = LiveAction(id: nextActionID, validity: ActionValidity(
                    stop: stopEpoch, epoch: stopEpoch.current, clock: clock, focus: humanFocus, window: window
                ))
                seats[id]?.action = action
                result = await run(intent, seat: id, window: window, declaredRisk: declaredRisk, action: action)
                action.validity.seal(.deadline)
                if seats[id]?.action === action { seats[id]?.action = nil }
            }
        } else {
            result = receipt(id, intent, .refused(.leaseLost))
        }
        hub.emit(.finished(result))
        return result
    }

    /// Every path to a permit goes around this loop. Each round resolves the target afresh and
    /// then checks, with no await until the permit is minted: interruption, stop latch, lease,
    /// human focus, target identity and risk. A prompt of any kind starts a new round.
    private func run(
        _ intent: Intent, seat: SeatID, window: WindowRef, declaredRisk: RiskLevel, action: LiveAction
    ) async -> ActionReceipt {
        var proximity: Proximity?
        func finish(
            _ outcome: ActionReceipt.Outcome, _ backend: BackendKind? = nil,
            report: HumanGuard.Report? = nil, unreleased: Set<BackendKind> = []
        ) -> ActionReceipt {
            receipt(seat, intent, outcome, backend: backend, proximity: proximity, guardReport: report, unreleased: unreleased)
        }
        func stopped(_ cause: StopCause, _ backend: BackendKind? = nil, unreleased: Set<BackendKind> = []) -> ActionReceipt {
            finish(.stopped(cause, eventsPosted: action.validity.eventsPosted), backend, unreleased: unreleased)
        }

        var approvedRisk: RiskAssessment?
        var approvedTakeover: RiskAssessment?
        var prompts = 0
        var skipped: Set<BackendKind> = []
        var refusal: Refusal?
        while true {
            let before = freshContext(seat: seat, window: window)
            proximity = before.proximity
            guard before.proximity != .sameWindow else { return finish(.refused(.wouldDivertHumanInput)) }
            let resolved: RiskAssessment
            switch await classify(intent, context: before, action: action) {
            case .value(let assessment): resolved = assessment
            case .deadline: resolved = RiskAssessment(level: .unclassified)
            case .interrupted(let cause): return stopped(cause)
            }
            let assessed = RiskAssessment(
                level: max(resolved.level, declaredRisk), label: resolved.label, identity: resolved.identity
            )

            // Admission: synchronous from here until the permit is minted or a prompt is shown.
            if let cause = action.interrupted { return stopped(cause) }
            guard !latched, stopEpoch.current == action.validity.epoch else { return stopped(.humanStop) }
            guard seats[seat]?.lease == window else { return finish(.refused(.leaseLost)) }
            let context = freshContext(seat: seat, window: window)
            proximity = context.proximity
            guard context.proximity != .sameWindow else { return finish(.refused(.wouldDivertHumanInput)) }
            if let basis = approvedRisk ?? approvedTakeover {
                guard let identity = assessed.identity, identity == basis.identity else {
                    return finish(.refused(.staleElement))
                }
            }

            if assessed.level > .safe, !(approvedRisk.map { $0.covers(assessed) } ?? false) {
                guard prompts < EngineLimits.maxPromptsPerAction else { return finish(.refused(.staleElement)) }
                prompts += 1
                switch await confirm(.risk(assessed.level), label: assessed.label, context: context, intent: intent, action: action) {
                case .approved: approvedRisk = assessed
                case .denied: return finish(.denied(.risk(assessed.level)))
                case .interrupted(let cause): return stopped(cause)
                }
                continue
            }

            guard let choice = chooseBackend(intent, context: context, skipping: skipped, refusal: &refusal) else {
                return finish(.refused(refusal ?? .noBackend))
            }
            if choice.plan == .takeOverPointer, approvedTakeover == nil {
                guard prompts < EngineLimits.maxPromptsPerAction else { return finish(.refused(.staleElement)) }
                prompts += 1
                switch await confirm(.pointerTakeover, label: assessed.label, context: context, intent: intent, action: action) {
                case .approved: approvedTakeover = assessed
                case .denied:
                    skipped.insert(choice.kind)
                    refusal = refusal ?? .needsPointerTakeover
                case .interrupted(let cause): return stopped(cause)
                }
                continue
            }

            let kind = choice.kind
            let backend = choice.backend
            action.backend = kind
            action.validity.arm(fits: Self.guardFit(
                intent: intent, context: context, backend: backend, plan: choice.plan, policy: guardPolicy
            ))
            hub.emit(.acting(seat, window, intent.kind, intent.target, kind))
            let deadline = clock.now + limits.actionTimeout
            let validity = action.validity
            let plan = choice.plan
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
            case .value(.failure(.notDispatched(let reason))) where validity.eventsPosted == 0:
                action.backend = nil
                skipped.insert(kind)
                refusal = refusal ?? Self.refusal(for: reason)
                continue
            case .value(.failure(.notDispatched)):
                let seen = Observation("backend reported nothing dispatched after \(validity.eventsPosted) authorized events")
                return finish(.uncertain(seen), kind, unreleased: await endAndRelease(kind, seat: seat, window: window, action: action))
            case .value(.failure(.dispatchedUnverified(let seen))):
                return finish(.uncertain(seen), kind, unreleased: await endAndRelease(kind, seat: seat, window: window, action: action))
            case .value(.failure(.deadline)):
                let unreleased = await endAndRelease(kind, seat: seat, window: window, action: action)
                return finish(.uncertain(Observation("permit deadline passed during dispatch")), kind, unreleased: unreleased)
            case .value(.failure(.stopped)):
                let cause = action.interrupted ?? (validity.focusLost ? .humanTookFocus : .humanStop)
                return stopped(cause, kind, unreleased: await endAndRelease(kind, seat: seat, window: window, action: action))
            case .deadline:
                let unreleased = await endAndRelease(kind, seat: seat, window: window, action: action)
                return finish(.uncertain(Observation("backend did not return before the deadline")), kind, unreleased: unreleased)
            case .interrupted(.seatClosed):
                return stopped(.seatClosed, kind)
            case .interrupted(let cause):
                // The interruption already sealed the permit; release what the backend may hold.
                return stopped(cause, kind, unreleased: await releaseInput(seat: seat, window: window, kinds: [kind]))
            }
        }
    }

    private func freshContext(seat: SeatID, window: WindowRef) -> OfferContext {
        OfferContext(seat: seat, window: window, proximity: Proximity(target: window, humanKeyWindow: humanFocus.humanKeyWindow))
    }

    private struct Choice {
        let kind: BackendKind
        let backend: any InputBackend
        let plan: HumanGuard.Plan
    }

    private func chooseBackend(
        _ intent: Intent, context: OfferContext, skipping skipped: Set<BackendKind>, refusal: inout Refusal?
    ) -> Choice? {
        for kind in Self.backendOrder(for: intent) where !skipped.contains(kind) {
            guard let backend = backends[kind], let offer = backend.offer(intent, context: context) else { continue }
            guard let plan = guardPolicy.plan(for: offer, context: context) else {
                refusal = refusal ?? (offer.disturbances.contains(.systemCursor) ? .needsPointerTakeover : .wouldDivertHumanInput)
                continue
            }
            return Choice(kind: kind, backend: backend, plan: plan)
        }
        return nil
    }

    /// Whether the chosen plan still fits when the human's focus moves during the gesture: the
    /// backend is asked again for the new proximity and the policy must pick the same plan.
    private static func guardFit(
        intent: Intent, context: OfferContext, backend: any InputBackend, plan: HumanGuard.Plan, policy: any GuardPolicy
    ) -> @Sendable (Proximity) -> Bool {
        { now in
            guard now != .sameWindow else { return false }
            guard now != context.proximity else { return true }
            let moved = OfferContext(seat: context.seat, window: context.window, proximity: now)
            guard let offer = backend.offer(intent, context: moved) else { return false }
            return policy.plan(for: offer, context: moved) == plan
        }
    }

    /// Ends the permit after a backend failed or overran, then releases what it may hold.
    private func endAndRelease(_ kind: BackendKind, seat: SeatID, window: WindowRef, action: LiveAction) async -> Set<BackendKind> {
        action.validity.seal(.deadline)
        return await releaseInput(seat: seat, window: window, kinds: [kind])
    }

    private func classify(_ intent: Intent, context: OfferContext, action: LiveAction) async -> Raced<RiskAssessment> {
        await bounded(action, until: clock.now + limits.actionTimeout) { [classifier] in
            await classifier.classify(intent, context: context)
        }
    }

    private enum Confirmation { case approved, denied, interrupted(StopCause) }

    private func confirm(
        _ reason: ConfirmationReason, label: String?, context: OfferContext, intent: Intent, action: LiveAction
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

    /// The only caller of `releaseAll`. Releases for one seat run one after another, in a task
    /// the caller cannot cancel, and the wait is bounded by `releaseTimeout`. Input not confirmed
    /// released is recorded against the window while the seat still holds it.
    private func releaseInput(seat: SeatID, window: WindowRef?, kinds: [BackendKind]) async -> Set<BackendKind> {
        let targets = kinds.compactMap { backends[$0] }
        guard !targets.isEmpty else { return [] }
        let clock = self.clock
        let deadline = clock.now + limits.releaseTimeout
        let finished = KindSet()
        let arbiter = Arbiter<Void>()
        let previous = releaseChains[seat]
        releaseChains[seat] = Task.detached {
            await previous?.value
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
        let released = finished.value
        let unreleased = Set(targets.map(\.kind)).subtracting(released)
        if let window, leaseHolders[window] == seat {
            let stuck = (stuckInput[window] ?? []).subtracting(released).union(unreleased)
            stuckInput[window] = stuck.isEmpty ? nil : stuck
        }
        return unreleased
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

    /// Seals the permit first: no event is authorized after an interruption, and the receipt's
    /// event count is final when it is read.
    func interrupt(_ cause: StopCause) {
        validity.seal(cause == .humanStop ? .stopped : .deadline)
        if interrupted == nil { interrupted = cause }
        onInterrupt?(cause)
    }
}

private extension RiskAssessment {
    /// An approval of `self` also covers `other` when it is the same target, shown with the same
    /// label, at the same or a lower level.
    func covers(_ other: RiskAssessment) -> Bool {
        identity != nil && identity == other.identity && label == other.label && level >= other.level
    }
}
