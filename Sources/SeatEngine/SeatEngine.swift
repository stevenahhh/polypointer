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

    /// The engine's state, taken in one step, so its parts agree with each other.
    public func snapshot() async -> EngineSnapshot { await engine.snapshot() }

    /// Call this when the app of a leased window says something new about itself, for example another
    /// bundle identifier. If the deny list denies the app as it is now, the lease ends: its action
    /// stops with `leaseDenied`, input is released, and a window whose input was not confirmed
    /// released stays out of leasing. Returns false when there was no such lease, or it is ending
    /// already; otherwise returns after the release, also if the seat or the window closed meanwhile.
    @discardableResult
    public func endLeaseIfDenied(_ candidate: LeaseCandidate) async -> Bool { await engine.endLeaseIfDenied(candidate) }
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
    /// Releases still running, at most one per seat and backend, with the callers waiting for each.
    /// While one runs, that backend gets no new action from that seat.
    private var releasing: [ReleaseKey: [ReleaseWait]] = [:]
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

    public nonisolated func cursorEvents() -> AsyncStream<CursorUpdate> { hub.subscribe() }

    public var isStopped: Bool { latched }

    /// Offered by `SeatHost` only: the MCP host has no use for the seats of other clients.
    func snapshot() -> EngineSnapshot {
        EngineSnapshot(
            position: hub.position, isStopped: latched, stopEpoch: stopEpoch.current,
            seats: seats.sorted { $0.key.slot < $1.key.slot }.map { id, seat in
                EngineSnapshot.Seat(id: id, lease: seat.lease, runningAction: seat.action?.intent)
            },
            stuckInput: stuckInput
        )
    }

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
        // A closed seat never releases again, so a release that hangs forever leaves no entry here.
        for kind in backends.keys {
            for wait in releasing.removeValue(forKey: ReleaseKey(seat: id, kind: kind)) ?? [] { wait.arbiter.settle(()) }
        }
        return .closed(unreleased: unreleased.union(stuck))
    }

    public func lease(_ candidate: LeaseCandidate, for id: SeatID) throws(LeaseError) {
        if Task.isCancelled { throw .cancelled }
        guard let seat = seats[id] else { throw .unknownSeat }
        guard seat.action == nil, !seat.isLosingLease else { throw .seatBusy }
        guard !denyList.denies(candidate.bundleIdentifier) else {
            throw candidate.bundleIdentifier == nil ? .unidentifiedApp : .denied
        }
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

    /// The seat holds the window until the release is over, so input that was not released is
    /// recorded against it. Until then the seat neither acts nor takes another window.
    func endLeaseIfDenied(_ candidate: LeaseCandidate) async -> Bool {
        let window = candidate.window
        guard denyList.denies(candidate.bundleIdentifier), let id = leaseHolders[window],
              let seat = seats[id], !seat.isLosingLease
        else { return false }
        seats[id]?.isLosingLease = true
        if let action = seat.action {
            action.interrupt(.leaseDenied)
            await action.ended.wait()
        }
        // The window may have closed meanwhile, or the seat, which then releases by itself.
        if seats[id]?.lease == window {
            _ = await releaseInput(seat: id, window: window, kinds: Array(backends.keys))
            // A seat that closed during the release keeps the window until its own release is over.
            if seats[id] != nil { vacate(window, from: id) }
        }
        seats[id]?.isLosingLease = false
        return true
    }

    /// The only place a window leaves a seat (lease switch, close, disconnect, window close, denial).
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

    /// Acts only in `window`: if the seat holds another one by now, the action is refused as
    /// `leaseLost` and nothing is posted. For a caller that awaited something since it read the lease.
    public func perform(
        _ intent: Intent, seat id: SeatID, in window: WindowRef?, declaredRisk: RiskLevel = .safe
    ) async -> ActionReceipt {
        guard latched || seats[id]?.lease == window else {
            let refused = receipt(id, intent, .refused(.leaseLost))
            hub.emit(.finished(refused))
            return refused
        }
        // The same actor, so nothing runs between the check and the start of the action.
        return await perform(intent, seat: id, declaredRisk: declaredRisk)
    }

    public func perform(_ intent: Intent, seat id: SeatID, declaredRisk: RiskLevel = .safe) async -> ActionReceipt {
        let result: ActionReceipt
        if latched {
            result = receipt(id, intent, .stopped(.humanStop, eventsPosted: 0))
        } else if let seat = seats[id], let window = seat.lease, !seat.isLosingLease {
            if seat.action != nil {
                result = receipt(id, intent, .refused(.busy))
            } else {
                nextActionID += 1
                let action = LiveAction(id: nextActionID, intent: intent.kind, validity: ActionValidity(
                    stop: stopEpoch, epoch: stopEpoch.current, clock: clock, focus: humanFocus, window: window
                ))
                seats[id]?.action = action
                result = await run(intent, seat: id, window: window, declaredRisk: declaredRisk, action: action)
                action.validity.seal(.deadline)
                if seats[id]?.action === action { seats[id]?.action = nil }
                action.ended.settle(())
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
            let before = freshContext(seat: seat, window: window)?.context
            proximity = before?.proximity
            guard let before, before.proximity != .sameWindow else { return finish(.refused(.wouldDivertHumanInput)) }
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
            let admitted = freshContext(seat: seat, window: window)
            proximity = admitted?.context.proximity
            guard let (context, mark) = admitted, context.proximity != .sameWindow else {
                return finish(.refused(.wouldDivertHumanInput))
            }
            if let basis = approvedRisk ?? approvedTakeover {
                guard let identity = assessed.identity, identity == basis.identity else {
                    return finish(.refused(.staleElement))
                }
            }

            // An approval of an unknown target could never be honored, so neither prompt asks for one.
            let mayPrompt = assessed.identity != nil && prompts < EngineLimits.maxPromptsPerAction
            if assessed.level > .safe, !(approvedRisk.map { $0.covers(assessed) } ?? false) {
                guard mayPrompt else { return finish(.refused(.staleElement)) }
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
                guard mayPrompt else { return finish(.refused(.staleElement)) }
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
            action.validity.arm(since: mark, fits: Self.guardFit(
                intent: intent, context: context, backend: backend, plan: choice.plan, policy: guardPolicy
            ))
            hub.emit(.acting(seat, window, intent.kind, intent.target, kind))
            let deadline = clock.now + limits.actionTimeout
            let validity = action.validity
            let plan = choice.plan
            var raced = await bounded(action, until: deadline) { () -> Result<Delivery, ActionError> in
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

            if case .value(let result) = raced {
                let believed = Self.believed(result, refusal: validity.refusal)
                if let cause = Self.cutCause(believed, interrupted: action.interrupted, focusLoss: validity.focusLoss) {
                    return stopped(cause, kind, unreleased: await endAndRelease(kind, seat: seat, window: window, action: action))
                }
                raced = .value(believed)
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
                // A stop of the human would have interrupted the action, so there was none.
                let unreleased = await endAndRelease(kind, seat: seat, window: window, action: action)
                return finish(.uncertain(Observation("backend stopped by itself")), kind, unreleased: unreleased)
            case .deadline:
                let unreleased = await endAndRelease(kind, seat: seat, window: window, action: action)
                return finish(.uncertain(Observation("backend did not return before the deadline")), kind, unreleased: unreleased)
            case .interrupted(.seatClosed):
                return stopped(.seatClosed, kind)
            case .interrupted(let cause):
                // The interruption already sealed the permit; release what the backend may hold.
                return stopped(cause, kind, unreleased: await releaseAfterAction(kind, seat: seat, window: window))
            }
        }
    }

    /// What a backend's answer is worth when its permit refused an event. Success is not believed,
    /// because the action did not run to its end, and `stopped` gives way to the real refusal.
    static func believed(_ result: Result<Delivery, ActionError>, refusal: ActionError?) -> Result<Delivery, ActionError> {
        switch result {
        case .success, .failure(.stopped): refusal.map { .failure($0) } ?? result
        case .failure: result
        }
    }

    /// Why the permit ended the action, or nil when it did not or when only the deadline passed. An
    /// interruption seals the permit, and a backend that is refused by the seal cannot tell a close
    /// from a passed deadline.
    static func cutCause(
        _ result: Result<Delivery, ActionError>, interrupted: StopCause?, focusLoss: StopCause?
    ) -> StopCause? {
        switch result {
        case .failure(.stopped), .failure(.deadline): interrupted ?? focusLoss
        case .success, .failure(.notDispatched), .failure(.dispatchedUnverified): nil
        }
    }

    /// Nil when the human may be in the window but that is not known. Backends and the guard policy
    /// need a context, so neither is ever asked about such a window.
    private func freshContext(seat: SeatID, window: WindowRef) -> (context: OfferContext, mark: HumanFocusMark)? {
        let trail = humanFocus.trail(since: nil)
        return Proximity(target: window, humanFocus: trail.current).map { proximity in
            (OfferContext(seat: seat, window: window, proximity: proximity), trail.mark)
        }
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
            guard releasing[ReleaseKey(seat: context.seat, kind: kind)] == nil else {
                refusal = refusal ?? .busy
                continue
            }
            guard let plan = guardPolicy.plan(for: offer, context: context) else {
                refusal = refusal ?? (offer.disturbances.contains(.systemCursor) ? .needsPointerTakeover : .wouldDivertHumanInput)
                continue
            }
            return Choice(kind: kind, backend: backend, plan: plan)
        }
        return nil
    }

    /// Whether the chosen plan also fits a place the human's focus moved to during the gesture: the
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
        return await releaseAfterAction(kind, seat: seat, window: window)
    }

    /// Releases what an ended action's backend may hold. When the seat closed meanwhile,
    /// `closeSeat` has already released every backend: this joins that release, or reads its
    /// recorded result once it is over.
    private func releaseAfterAction(_ kind: BackendKind, seat: SeatID, window: WindowRef) async -> Set<BackendKind> {
        if seats[seat] == nil, releasing[ReleaseKey(seat: seat, kind: kind)] == nil {
            return (stuckInput[window] ?? []).intersection([kind])
        }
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

    /// The only caller of `releaseAll`. Every backend releases in its own task, which the caller
    /// cannot cancel, so a hung one holds up no other; the wait is bounded by `releaseTimeout`.
    /// A release of a backend that is still releasing this seat joins the running call: the permit
    /// was sealed before that call started and none is minted while it runs, so it covers all of
    /// the seat's input. Input not confirmed released is recorded against the window while the
    /// seat still holds it.
    private func releaseInput(seat: SeatID, window: WindowRef?, kinds: [BackendKind]) async -> Set<BackendKind> {
        guard !kinds.isEmpty else { return [] }
        let clock = self.clock
        let deadline = clock.now + limits.releaseTimeout
        let wait = ReleaseWait(pending: Set(kinds))
        let arbiter = wait.arbiter
        for kind in kinds {
            guard let backend = backends[kind] else { preconditionFailure("release of an unknown backend") }
            let key = ReleaseKey(seat: seat, kind: kind)
            if releasing[key] != nil {
                releasing[key]?.append(wait)
                continue
            }
            releasing[key] = [wait]
            Task.detached { [weak self] in
                await backend.releaseAll(seat: seat)
                await self?.releaseFinished(key)
            }
        }
        let timer = Task.detached {
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            arbiter.settle(())
        }
        await arbiter.wait()
        timer.cancel()
        let unreleased = wait.pending
        for kind in unreleased { releasing[ReleaseKey(seat: seat, kind: kind)]?.removeAll { $0 === wait } }
        if let window, !unreleased.isEmpty, leaseHolders[window] == seat {
            stuckInput[window, default: []].formUnion(unreleased)
        }
        return unreleased
    }

    /// A backend's release returned, in time or late. The window the seat still holds is no longer
    /// stuck for it; a window that already left the seat stays quarantined until it closes.
    private func releaseFinished(_ key: ReleaseKey) {
        guard let waits = releasing.removeValue(forKey: key) else { return }
        if let window = leaseHolders.first(where: { $0.value == key.seat })?.key {
            stuckInput[window]?.remove(key.kind)
            if stuckInput[window]?.isEmpty == true { stuckInput[window] = nil }
        }
        for wait in waits {
            wait.pending.remove(key.kind)
            if wait.pending.isEmpty { wait.arbiter.settle(()) }
        }
    }
}

private struct ReleaseKey: Hashable {
    let seat: SeatID
    let kind: BackendKind
}

/// Actor-confined state of one caller waiting for releases to return.
private final class ReleaseWait {
    var pending: Set<BackendKind>
    let arbiter = Arbiter<Void>()

    init(pending: Set<BackendKind>) { self.pending = pending }
}

private struct Seat {
    var lease: WindowRef?
    var action: LiveAction?
    /// Set while the lease ends because its app is denied.
    var isLosingLease = false
}

/// Actor-confined state of the one action a seat may run.
private final class LiveAction {
    let id: UInt64
    let intent: IntentKind
    let validity: ActionValidity
    var backend: BackendKind?
    var interrupted: StopCause?
    var onInterrupt: (@Sendable (StopCause) -> Void)?
    /// Settled when the action has released its input and left the seat; it has one waiter at most.
    let ended = Arbiter<Void>()

    init(id: UInt64, intent: IntentKind, validity: ActionValidity) {
        self.id = id
        self.intent = intent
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
