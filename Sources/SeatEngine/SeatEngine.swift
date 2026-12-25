@_spi(PermitMint) import SeatCore
import Synchronization

/// Owns the seats, the leases, the stop latch and the release of input. That state is private to
/// this file: the loop that runs an action asks for it and cannot change it.
public actor SeatEngine: CursorStream {
    let backends: [BackendKind: any InputBackend]
    let humanFocus: any HumanFocusSource
    let clock: any EngineClock
    private let denyList: LeaseDenyList
    let classifier: any RiskClassifier
    let gate: any ConfirmationGate
    let guardPolicy: any GuardPolicy
    let limits: EngineLimits
    /// Nil when nobody knows about tabs.
    public nonisolated let tabs: (any TabSource)?
    let stopEpoch = StopEpoch()
    let hub = CursorHub()

    private var seats: [SeatID: Seat] = [:]
    /// Until their window closes. A control that changes gets a new identity.
    var tooLate: Set<LateTarget> = []
    private var leaseHolders: [WindowRef: SeatID] = [:]
    /// Input not confirmed released, per window. Such a window is never leased to another seat, and once it leaves
    /// its seat it stays out of leasing until the release has returned.
    private var stuckInput: [WindowRef: Set<BackendKind>] = [:]
    /// Releases still running, at most one per seat and backend, with the callers waiting for each.
    /// While one runs, that backend gets no new action from that seat.
    private var releasing: [ReleaseKey: [ReleaseWait]] = [:]
    private let releases = InputReleases()
    /// Windows that left their seat, until `vacated` was told. Nobody leases them before that, also when they closed:
    /// an app can hide a closed window and show it again.
    private var leaving: [UInt64: Departure] = [:]
    private var nextDeparture: UInt64 = 0
    /// Of the windows that a seat holds.
    private var leases: [WindowRef: Lease] = [:]
    private(set) var stopCause: StopCause?
    /// Why nobody may act right now, whatever was reported before.
    private let session: @Sendable () -> StopCause?
    private var nextSerial: UInt64 = 0
    /// Until their input was released. Readable while the engine does not answer.
    private let openSeats = Mutex<Set<SeatID>>([])

    init(
        backends: [any InputBackend], humanFocus: any HumanFocusSource, denyList: LeaseDenyList,
        clock: any EngineClock, classifier: any RiskClassifier, gate: any ConfirmationGate,
        guardPolicy: any GuardPolicy, limits: EngineLimits, tabs: (any TabSource)?, session: @escaping @Sendable () -> StopCause?
    ) {
        self.backends = Dictionary(uniqueKeysWithValues: backends.map { ($0.kind, $0) })
        self.humanFocus = humanFocus
        self.denyList = denyList
        self.clock = clock
        self.classifier = classifier
        self.gate = gate
        self.guardPolicy = guardPolicy
        self.limits = limits
        self.tabs = tabs
        self.session = session
    }

    public nonisolated func cursorEvents() -> AsyncStream<CursorUpdate> { hub.subscribe() }

    public var isStopped: Bool { stopCause != nil }

    /// Why nothing of the Mac may be read or done for an agent right now, asked afresh: a sleep or a lock that
    /// nobody has reported yet, and a stop that is on its way, count too.
    public func currentStop() -> StopCause? {
        checkSession()
        return stopCause
    }

    /// How many stops there were so far. A resume does not lower it, so a call that began with another number was stopped
    /// meanwhile.
    public nonisolated var stopCount: UInt64 { stopEpoch.current }

    /// Offered by `SeatHost` only: the MCP host has no use for the seats of other clients.
    /// A stop that is on its way counts, because no permit is valid any more.
    func snapshot() -> EngineSnapshot {
        // Read first, so that a stop in between is not hidden by an epoch that seems to include it.
        let epoch = stopEpoch.current, requested = stopEpoch.requested
        return EngineSnapshot(
            position: hub.position, isStopped: isStopped || requested != nil, stopCause: stopCause ?? stopEpoch.first ?? requested, stopEpoch: epoch,
            seats: seats.sorted { $0.key.slot < $1.key.slot }.map { id, seat in
                EngineSnapshot.Seat(id: id, lease: seat.lease, runningAction: seat.action?.intent)
            },
            stuckInput: stuckInput,
            leaving: Set(leaving.values.map(\.window)).union(leaseHolders.filter { seats[$0.value] == nil }.keys)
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
        openSeats.withLock { _ = $0.insert(id) }
        hub.emit(.opened(id))
        return id
    }

    /// Ends the seat's action, releases every backend's input exactly once (even when the caller
    /// is cancelled), then lets the window go through `vacate`. The permit is void before this waits for the
    /// engine.
    @discardableResult
    public nonisolated func closeSeat(_ id: SeatID) async -> SeatClosure {
        stopEpoch.running.end(of: id, for: .seatClosed)
        return await close(id)
    }

    private func close(_ id: SeatID) async -> SeatClosure {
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
        openSeats.withLock { _ = $0.remove(id) }
        return .closed(unreleased: unreleased.union(stuck))
    }

    /// With `stops`, the `stopCount` at the start of the call, no window is taken during a stop or after one that came
    /// since then.
    public func lease(_ candidate: LeaseCandidate, for id: SeatID, unlessStoppedSince stops: UInt64? = nil) throws(LeaseError) {
        if Task.isCancelled { throw .cancelled }
        if let stops { guard currentStop() == nil, stopCount == stops else { throw .stopped } }
        guard let seat = seats[id] else { throw .unknownSeat }
        guard seat.action == nil, !seat.isLosingLease else { throw .seatBusy }
        guard !denyList.denies(candidate.bundleIdentifier) else {
            throw candidate.bundleIdentifier == nil ? .unidentifiedApp : .denied
        }
        let holder = leaseHolders[candidate.window]
        if let holder, holder != id { throw .heldByAnotherSeat }
        if holder == nil, candidate.otherTabs.contains(where: { leaseHolders[$0].map { $0 != id } == true }) { throw .otherTabHeld }
        if holder == nil, leaving.values.contains(where: { $0.mayBe(candidate) }) { throw .inputNotReleased }
        if let previous = seat.lease, previous != candidate.window { vacate(previous, from: id) }
        // What is left belongs to a window that is gone and had the same number.
        if holder == nil {
            stuckInput[candidate.window] = nil
            leases[candidate.window] = Lease(earlierReleases: Set(releases.running(for: id).values))
        }
        seats[id]?.lease = candidate.window
        leaseHolders[candidate.window] = id
        leases[candidate.window]?.identity = candidate.identity
        hub.emit(.leased(id, candidate.window))
    }

    public func leasedWindow(for id: SeatID) -> WindowRef? { seats[id]?.lease }

    func remember(_ approval: UnusedApproval, for id: SeatID) { seats[id]?.approvalWithOldTexts = approval }

    func mayFollowLinks(in load: String, _ id: SeatID) -> Bool { seats[id]?.linkLoad == load }

    func allowLinks(in load: String, for id: SeatID) { seats[id]?.linkLoad = load }

    func keepLinks(in load: String, for id: SeatID) { if seats[id]?.linkLoad != load { seats[id]?.linkLoad = nil } }

    /// Whether this approval went unused before. It is told once.
    func takeUnused(_ approval: UnusedApproval, for id: SeatID) -> Bool {
        guard seats[id]?.approvalWithOldTexts == approval else { return false }
        seats[id]?.approvalWithOldTexts = nil
        return true
    }

    /// The window catalog reports a closed window: the action in flight on it stops and its lease ends. Input that
    /// was not released still keeps it out of leasing. The permit is void before this waits for the engine.
    public nonisolated func windowClosed(_ window: WindowRef) async {
        stopEpoch.running.end(in: window, for: .windowClosed)
        await forget(window)
    }

    private func forget(_ window: WindowRef) {
        tooLate = tooLate.filter { $0.window != window }
        guard let holder = leaseHolders[window] else { return }
        seats[holder]?.action?.interrupt(.windowClosed)
        vacate(window, from: holder)
    }

    /// The seat holds the window until the release is over, so input that was not released is
    /// recorded against it. Until then the seat neither acts nor takes another window.
    nonisolated func endLeaseIfDenied(_ candidate: LeaseCandidate) async -> Bool {
        guard denyList.denies(candidate.bundleIdentifier) else { return false }
        stopEpoch.running.end(in: candidate.window, for: .leaseDenied)
        return await endDeniedLease(candidate)
    }

    private func endDeniedLease(_ candidate: LeaseCandidate) async -> Bool {
        let window = candidate.window
        guard let id = leaseHolders[window], let seat = seats[id], !seat.isLosingLease else { return false }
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
            seats[id]?.approvalWithOldTexts = nil
            seats[id]?.linkLoad = nil
            hub.emit(.leased(id, nil))
        }
        nextDeparture += 1
        leaving[nextDeparture] = Departure(window: window, seat: id, lease: leases.removeValue(forKey: window) ?? Lease())
        if let action = seats[id]?.action { action.departure = nextDeparture } else { tellVacated(nextDeparture, by: id) }
    }

    /// The wait for a release is bounded, but the release goes on after it, and until it returns a backend may
    /// still work in the window.
    private func tellVacated(_ departure: UInt64, by id: SeatID) {
        guard let lease = leaving[departure]?.lease else { return }
        let running = releases.running(for: id).values.filter(lease.covers)
        guard !running.isEmpty else { return endLeaving(departure) }
        Task.detached { [weak self] in
            for release in running { await release.value }
            await self?.endLeaving(departure)
        }
    }

    private func endLeaving(_ departure: UInt64) {
        guard let ended = leaving.removeValue(forKey: departure) else { return }
        if leaseHolders[ended.window] == nil, !leaving.values.contains(where: { $0.window == ended.window }) {
            stuckInput[ended.window] = nil
        }
        hub.emit(.vacated(ended.seat, ended.window))
    }

    /// Does not wait for the engine. No permit authorizes an event any more, so nothing is posted after the
    /// releases.
    nonisolated func releaseAtOnce() async {
        _ = stopEpoch.request(.humanStop)
        let seats = openSeats.withLock { $0 }
        await withTaskGroup(of: Void.self) { group in
            for seat in seats {
                for backend in backends.values { group.addTask { [releases] in await releases.release(seat, by: backend).value } }
            }
        }
    }

    /// The arrival of a stop that advanced the epoch before.
    func stop(for cause: StopCause, epoch: UInt64) {
        stopEpoch.arrived(epoch)
        latch(cause, epoch: epoch)
    }

    private func latch(_ cause: StopCause, epoch: UInt64) {
        // The news of two stops can arrive in any order.
        stopCause = stopCause ?? stopEpoch.first ?? cause
        hub.emit(.stopped(epoch: epoch))
        for (id, seat) in seats {
            seats[id]?.linkLoad = nil
            seat.action?.interrupt(cause)
        }
    }

    /// The news of a sleep or a locked screen can come late, so the state is looked at before an action
    /// starts and before its input is allowed. A stop can be requested during that look.
    func checkSession() {
        guard !isStopped else { return }
        let cause = session()
        takeRequestedStop()
        if !isStopped, let cause { latch(cause, epoch: stopEpoch.advance(for: cause)) }
    }

    /// A stop that is on its way counts already, so a receipt tells it although the action ended first.
    func takeRequestedStop() {
        if !isStopped, let cause = stopEpoch.requested { latch(cause, epoch: stopEpoch.current) }
    }

    func resume(since epoch: UInt64) {
        guard isStopped, stopEpoch.resume(since: epoch) else { return }
        stopCause = nil
        hub.emit(.resumed)
    }

    /// Acts only in `window`: if the seat holds another one by now, the action is refused as
    /// `leaseLost` and nothing is posted. For a caller that awaited something since it read the lease.
    public func perform(
        _ intent: Intent, seat id: SeatID, in window: WindowRef?, declaredRisk: RiskLevel = .safe
    ) async -> ActionReceipt {
        guard isStopped || seats[id]?.lease == window else {
            let refused = receipt(id, intent, .refused(.leaseLost))
            hub.emit(.finished(refused))
            return refused
        }
        // The same actor, so nothing runs between the check and the start of the action.
        return await perform(intent, seat: id, declaredRisk: declaredRisk)
    }

    public func perform(_ intent: Intent, seat id: SeatID, declaredRisk: RiskLevel = .safe) async -> ActionReceipt {
        let result: ActionReceipt
        // Taken first: a stop from here on voids the permit of this action.
        let epoch = stopEpoch.current
        checkSession()
        if let stopCause {
            result = receipt(id, intent, .stopped(stopCause, eventsPosted: 0))
        } else if let seat = seats[id], let window = seat.lease, !seat.isLosingLease {
            if seat.action != nil {
                result = receipt(id, intent, .refused(.busy))
            } else {
                let action = LiveAction(intent: intent.kind, validity: ActionValidity(
                    stop: stopEpoch, epoch: epoch, clock: clock, focus: humanFocus, window: window
                ))
                seats[id]?.action = action
                stopEpoch.running.add(action.validity, seat: id, window: window)
                result = await run(intent, seat: id, window: window, declaredRisk: declaredRisk, action: action)
                action.validity.seal(.deadline)
                stopEpoch.running.remove(action.validity)
                if seats[id]?.action === action { seats[id]?.action = nil }
                action.ended.settle(())
                if let departure = action.departure { tellVacated(departure, by: id) }
            }
        } else {
            result = receipt(id, intent, .refused(.leaseLost))
        }
        hub.emit(.finished(result))
        return result
    }

    /// Ends the permit after a backend failed or overran, then releases what it may hold.
    func endAndRelease(_ kind: BackendKind, seat: SeatID, window: WindowRef, action: LiveAction) async -> Set<BackendKind> {
        action.validity.seal(.deadline)
        return await releaseAfterAction(kind, seat: seat, window: window)
    }

    /// Releases what an ended action's backend may hold. When the seat closed meanwhile,
    /// `closeSeat` has already released every backend: this joins that release, or reads its
    /// recorded result once it is over.
    func releaseAfterAction(_ kind: BackendKind, seat: SeatID, window: WindowRef) async -> Set<BackendKind> {
        if seats[seat] == nil, !isReleasing(kind, for: seat) {
            return (stuckInput[window] ?? []).intersection([kind])
        }
        return await releaseInput(seat: seat, window: window, kinds: [kind])
    }

    func isReleasing(_ kind: BackendKind, for seat: SeatID) -> Bool {
        releasing[ReleaseKey(seat: seat, kind: kind)] != nil
    }

    /// Every backend releases in its own task, which the caller cannot cancel, so a hung one holds up no other; the wait is bounded by `releaseTimeout`.
    /// A release of a backend that is still releasing this seat joins the running call: the permit
    /// was sealed before that call started and none is minted while it runs, so it covers all of
    /// the seat's input, if the backend orders its events as `InputBackend.releaseAll` asks. Input
    /// not confirmed released is recorded against the window, also when it closed meanwhile.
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
            let release = releases.release(seat, by: backend)
            Task.detached { [weak self] in
                await release.value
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
        if let window {
            let running = releases.running(for: seat)
            func record(in lease: Lease?) -> Bool {
                let own = unreleased.filter { kind in running[kind].map { lease?.covers($0) == true } ?? false }
                if !own.isEmpty { stuckInput[window, default: []].formUnion(own) }
                return !own.isEmpty
            }
            if leaseHolders[window] == seat {
                _ = record(in: leases[window])
            } else if leaseHolders[window] == nil,
                      record(in: leaving.values.first { $0.window == window && $0.seat == seat }?.lease),
                      let stuck = stuckInput[window] {
                hub.emit(.inputStuck(window, unreleased: stuck))
            }
        }
        return unreleased
    }

    /// A backend's release returned, in time or late. The window the seat still holds is no longer
    /// stuck for it. One that already left the seat is free when all its releases have returned, see `endLeaving`.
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

/// Actor-confined state of one caller waiting for releases to return.
private final class ReleaseWait {
    var pending: Set<BackendKind>
    let arbiter = Arbiter<Void>()

    init(pending: Set<BackendKind>) { self.pending = pending }
}

private struct Lease {
    var identity: UInt64?
    /// Releases of the seat that ran already when it leased the window. Their backends get no action from the seat
    /// until they return, so none of them is of input in this window.
    var earlierReleases: Set<Task<Void, Never>> = []

    func covers(_ release: Task<Void, Never>) -> Bool { !earlierReleases.contains(release) }
}

/// A window that left its seat, whose input may not be released yet.
private struct Departure {
    let window: WindowRef
    let seat: SeatID
    let lease: Lease

    /// False only when it is certain that the candidate is another window with the same number.
    func mayBe(_ candidate: LeaseCandidate) -> Bool {
        guard window == candidate.window else { return false }
        guard let identity = lease.identity, let other = candidate.identity else { return true }
        return identity == other
    }
}

private struct Seat {
    var lease: WindowRef?
    var action: LiveAction?
    /// Set while the lease ends because its app is denied.
    var isLosingLease = false
    /// Set until the next prompt for the same kind of action on the same name, or until the lease ends.
    var approvalWithOldTexts: UnusedApproval?
    /// The load of the page in the leased window on which the person lets the agent follow links.
    var linkLoad: String?
}

/// What an approved action was too late for.
struct LateTarget: Hashable {
    let window: WindowRef
    let intent: IntentKind
    let identity: String
}

/// An approval that was not used because the texts around the target had changed. The identity is left
/// out: a driver may give the element a new one together with its new texts.
struct UnusedApproval: Hashable {
    let window: WindowRef
    let intent: IntentKind
    let label: String?
}
