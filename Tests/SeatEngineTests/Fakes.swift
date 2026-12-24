import SeatCore
import Synchronization
import Testing
@testable import SeatEngine

final class FakeClock: EngineClock {
    private struct State {
        var now = Moment(sinceOrigin: .zero)
        var sleepers: [UInt64: (deadline: Moment, continuation: CheckedContinuation<Void, any Error>)] = [:]
        var cancelled: Set<UInt64> = []
        var next: UInt64 = 0
        var countWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    var now: Moment { state.withLock { $0.now } }

    func sleep(until deadline: Moment) async throws {
        let id = state.withLock { state in
            state.next += 1
            return state.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let immediate: Result<Void, any Error>? = state.withLock { state in
                    if state.cancelled.remove(id) != nil { return .failure(CancellationError()) }
                    if deadline <= state.now { return .success(()) }
                    state.sleepers[id] = (deadline, continuation)
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) } else { resumeCountWaiters() }
            }
        } onCancel: {
            let sleeper = state.withLock { state in
                guard let sleeper = state.sleepers.removeValue(forKey: id) else {
                    state.cancelled.insert(id)
                    return CheckedContinuation<Void, any Error>?.none
                }
                return sleeper.continuation
            }
            sleeper?.resume(throwing: CancellationError())
        }
    }

    /// Returns once at least `count` sleepers are waiting on this clock.
    func waitForSleepers(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state in
                if state.sleepers.count >= count { return true }
                state.countWaiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    private func resumeCountWaiters() {
        let ready = state.withLock { state in
            let ready = state.countWaiters.filter { $0.count <= state.sleepers.count }
            state.countWaiters.removeAll { $0.count <= state.sleepers.count }
            return ready.map(\.continuation)
        }
        for continuation in ready { continuation.resume() }
    }

    /// Moves time forward; a sleeper that registers later with an earlier deadline returns at once.
    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now + duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.continuation)
        }
        for continuation in due { continuation.resume() }
    }
}

/// A one-shot event that any number of tasks can await.
final class Signal: Sendable {
    private let state = Mutex<(fired: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func fire() {
        let waiters = state.withLock { state in
            state.fired = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let fired = state.withLock { state in
                if !state.fired { state.waiters.append(continuation) }
                return state.fired
            }
            if fired { continuation.resume() }
        }
    }
}

struct TimedOut: Error {}

/// Bounds a test await, even when the operation ignores cancellation: the operation runs in its
/// own task and is abandoned at the limit, and `TimedOut` fails the test. Real time is only the
/// safety limit; no test relies on it passing.
func within<T: Sendable>(
    _ seconds: Int = 10, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let arbiter = Arbiter<Result<T, any Error>>()
    let work = Task {
        do { arbiter.settle(.success(try await operation())) } catch { arbiter.settle(.failure(error)) }
    }
    let timer = Task {
        guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
        arbiter.settle(.failure(TimedOut()))
    }
    let result = await arbiter.wait()
    timer.cancel()
    if case .failure(let error) = result, error is TimedOut { work.cancel() }
    return try result.get()
}

typealias Script = @Sendable (Intent, borrowing ActionPermit) async throws(ActionError) -> Delivery

final class FakeBackend: InputBackend {
    let kind: BackendKind
    let released = Signal()
    private let disturbances: Set<Disturbance>
    private let script: Script
    private let calls = Mutex<(performs: Int, releases: [SeatID])>((0, []))

    init(_ kind: BackendKind, disturbances: Set<Disturbance> = [], script: @escaping Script = FakeBackend.verified) {
        self.kind = kind
        self.disturbances = disturbances
        self.script = script
    }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer(disturbances: disturbances) }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        calls.withLock { $0.performs += 1 }
        return try await script(intent, permit)
    }

    func releaseAll(seat: SeatID) async {
        calls.withLock { $0.releases.append(seat) }
        released.fire()
    }

    var performCount: Int { calls.withLock { $0.performs } }
    var releases: [SeatID] { calls.withLock { $0.releases } }

    static let verified: Script = { _, permit throws(ActionError) in
        try permit.authorize()
        return Delivery(proof: .verified(Observation("element state changed")), guardReport: .clean)
    }

    /// Posts one event, then fails with `error`.
    static func failingAfterDispatch(_ error: ActionError) -> Script {
        { _, permit throws(ActionError) in
            try permit.authorize()
            throw error
        }
    }

    static func failing(_ error: ActionError) -> Script {
        { _, _ throws(ActionError) in throw error }
    }
}

/// A backend whose gesture pauses until the test resumes it. In `.midGesture` it posts "down",
/// pauses, then posts "up"; in `.afterLastEvent` it posts both and pauses before returning.
final class GestureBackend: InputBackend {
    enum Pause { case midGesture, afterLastEvent }

    let kind: BackendKind
    let started = Signal()
    let resume = Signal()
    let finished = Signal()
    let releaseEntered = Signal()
    private let pause: Pause
    private let releaseGate: Signal?
    private let sameAppDisturbances: Set<Disturbance>
    private let log = Mutex<(events: [String], lateError: ActionError?, releases: [SeatID], inFlight: Bool)>(([], nil, [], false))
    private let releaseEntries = Mutex(0)

    /// `releaseGate`, when given, holds every `releaseAll` until it fires. `sameAppDisturbances`
    /// is what the offer reports when the human is in another window of the target's app.
    init(
        _ kind: BackendKind = .cdp, pause: Pause = .midGesture, releaseGate: Signal? = nil,
        sameAppDisturbances: Set<Disturbance> = []
    ) {
        self.kind = kind
        self.pause = pause
        self.releaseGate = releaseGate
        self.sameAppDisturbances = sameAppDisturbances
    }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? {
        Offer(disturbances: context.proximity == .sameApp ? sameAppDisturbances : [])
    }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        log.withLock { $0.inFlight = true }
        defer {
            log.withLock { $0.inFlight = false }
            finished.fire()
        }
        try permit.authorize()
        log.withLock { $0.events.append("down") }
        if pause == .afterLastEvent {
            try permit.authorize()
            log.withLock { $0.events.append("up") }
        }
        started.fire()
        await resume.wait()
        if pause == .midGesture {
            do throws(ActionError) {
                try permit.authorize()
                log.withLock { $0.events.append("up") }
            } catch {
                log.withLock { $0.lateError = error }
                throw error
            }
        }
        return Delivery(proof: .verified(Observation("drop observed")), guardReport: .clean)
    }

    func releaseAll(seat: SeatID) async {
        releaseEntries.withLock { $0 += 1 }
        releaseEntered.fire()
        await releaseGate?.wait()
        log.withLock { $0.releases.append(seat) }
    }

    var events: [String] { log.withLock { $0.events } }
    var lateError: ActionError? { log.withLock { $0.lateError } }
    var releases: [SeatID] { log.withLock { $0.releases } }
    /// Calls to `releaseAll`, including one that has not returned.
    var releaseCalls: Int { releaseEntries.withLock { $0 } }
}

final class FakeFocus: HumanFocusSource {
    private let log: Mutex<HumanFocusLog>

    init(_ focus: HumanFocus) { log = Mutex(HumanFocusLog(focus)) }

    convenience init(_ window: WindowRef) { self.init(.window(window)) }

    func trail(since mark: HumanFocusMark?) -> HumanFocusTrail { log.withLock { $0.trail(since: mark) } }

    func set(_ focus: HumanFocus) { log.withLock { $0.record(focus) } }

    func set(_ window: WindowRef) { set(.window(window)) }
}

struct FixedRisk: RiskClassifier {
    let level: RiskLevel

    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        RiskAssessment(level: level, identity: "fixed-target")
    }
}

/// Returns the scripted assessments in order, one per call (the last repeats), and runs
/// `onCall` first.
final class ScriptedClassifier: RiskClassifier {
    private let steps: Mutex<[RiskAssessment]>
    private let count = Mutex(0)
    private let onCall: @Sendable () -> Void

    init(_ steps: [RiskAssessment], onCall: @escaping @Sendable () -> Void = {}) {
        self.steps = Mutex(steps)
        self.onCall = onCall
    }

    /// Each label is its own target identity.
    convenience init(level: RiskLevel, labels: [String], onCall: @escaping @Sendable () -> Void = {}) {
        self.init(labels.map { RiskAssessment(level: level, label: $0, identity: $0) }, onCall: onCall)
    }

    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment {
        onCall()
        count.withLock { $0 += 1 }
        return steps.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }
    }

    var calls: Int { count.withLock { $0 } }
}

/// Approves every request, records what was asked, and runs `onDecide` first.
final class RecordingGate: ConfirmationGate {
    private let asked = Mutex<[ConfirmationReason]>([])
    private let onDecide: @Sendable () -> Void

    init(onDecide: @escaping @Sendable () -> Void = {}) { self.onDecide = onDecide }

    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        onDecide()
        asked.withLock { $0.append(request.reason) }
        return .approved
    }

    var reasons: [ConfirmationReason] { asked.withLock { $0 } }
}

struct ApprovingGate: ConfirmationGate {
    var onDecide: @Sendable () -> Void = {}

    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        onDecide()
        return .approved
    }
}

/// Never answers; `entered` fires when it is asked.
final class SilentGate: ConfirmationGate {
    let entered = Signal()
    private let never = Signal()

    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer {
        entered.fire()
        await never.wait()
        return .approved
    }
}

struct TakeoverPolicy: GuardPolicy {
    func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? {
        offer.disturbances == [.systemCursor] ? .takeOverPointer : (offer.disturbances.isEmpty ? .verifyOnly : nil)
    }
}

/// Allows a focus borrow in the human's app and records the proximity it was asked about.
final class RecordingPolicy: GuardPolicy {
    private let seen = Mutex<[Proximity]>([])

    func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? {
        seen.withLock { $0.append(context.proximity) }
        return context.proximity == .sameApp ? .borrowFocus(context.window, budget: .milliseconds(100)) : .verifyOnly
    }

    var proximities: [Proximity] { seen.withLock { $0 } }
}

enum Fixture {
    static let humanWindow = WindowRef(pid: 100, windowID: 1)
    static let humanSecondWindow = WindowRef(pid: 100, windowID: 2)
    static let agentWindow = WindowRef(pid: 200, windowID: 10)
    static let otherAgentWindow = WindowRef(pid: 200, windowID: 11)
    static let limits = EngineLimits(actionTimeout: .seconds(5), confirmationTimeout: .seconds(30), releaseTimeout: .seconds(1))
    static let click = Intent.click(.point(WindowPoint(x: 10, y: 20)))

    static func candidate(_ window: WindowRef, _ bundle: String? = "com.example.editor") -> LeaseCandidate {
        LeaseCandidate(window: window, bundleIdentifier: bundle)
    }
}

/// The engine under test. Every call is bounded by `within`, so a regression fails instead of hanging.
struct Harness: Sendable {
    let host: SeatHost
    let focus: FakeFocus
    let clock: FakeClock

    init(
        _ backends: [any InputBackend],
        focus: FakeFocus = FakeFocus(Fixture.humanWindow),
        classifier: any RiskClassifier = FixedRisk(level: .safe),
        gate: any ConfirmationGate = DenyingConfirmationGate(),
        guardPolicy: any GuardPolicy = VerifyOnlyGuardPolicy(),
        clock: FakeClock = FakeClock()
    ) throws {
        self.focus = focus
        self.clock = clock
        host = SeatHost(
            backends: backends, humanFocus: self.focus, denyList: try LeaseDenyList.bundled(), clock: clock,
            classifier: classifier, gate: gate, guardPolicy: guardPolicy, limits: Fixture.limits
        )
    }

    var engine: SeatEngine { host.engine }

    func open() async throws -> SeatID { try await within { try await engine.openSeat() } }

    func lease(_ window: WindowRef, _ bundle: String? = "com.example.editor", for seat: SeatID) async throws {
        try await within { try await engine.lease(Fixture.candidate(window, bundle), for: seat) }
    }

    func seat(leasing window: WindowRef = Fixture.agentWindow) async throws -> SeatID {
        let seat = try await open()
        try await lease(window, for: seat)
        return seat
    }

    func perform(_ intent: Intent = Fixture.click, _ seat: SeatID, risk: RiskLevel = .safe) async throws -> ActionReceipt {
        try await within { await engine.perform(intent, seat: seat, declaredRisk: risk) }
    }

    func start(_ intent: Intent = Fixture.click, _ seat: SeatID) -> Task<ActionReceipt, any Error> {
        Task { try await perform(intent, seat) }
    }

    func close(_ seat: SeatID) async throws -> SeatClosure { try await within { await engine.closeSeat(seat) } }

    func stop() async throws { try await within { await host.stopAll() } }

    func resume() async throws { try await within { await host.resume() } }

    func windowClosed(_ window: WindowRef) async throws { try await within { await engine.windowClosed(window) } }

    func leased(_ seat: SeatID) async throws -> WindowRef? { try await within { await engine.leasedWindow(for: seat) } }
}

func wait(_ signal: Signal) async throws { try await within { await signal.wait() } }

func value(_ task: Task<ActionReceipt, any Error>) async throws -> ActionReceipt {
    try await within { try await task.value }
}
