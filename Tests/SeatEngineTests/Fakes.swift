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
                if let immediate { continuation.resume(with: immediate) }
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

    /// Moves time forward; sleepers registered later with an earlier deadline return at once.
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

/// Bounds a test await. Real time is only the safety limit, never what a test relies on.
func within<T: Sendable>(_ seconds: Int = 10, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            return nil
        }
        let first = try await group.next()!
        group.cancelAll()
        guard let value = first else { throw TimedOut() }
        return value
    }
}

typealias Script = @Sendable (Intent, borrowing ActionPermit) async throws(ActionError) -> Delivery

final class FakeBackend: InputBackend {
    let kind: BackendKind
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

    func releaseAll(seat: SeatID) async { calls.withLock { $0.releases.append(seat) } }

    var performCount: Int { calls.withLock { $0.performs } }
    var releases: [SeatID] { calls.withLock { $0.releases } }

    static let verified: Script = { _, permit throws(ActionError) in
        try permit.authorize()
        return Delivery(proof: .verified(Observation("element state changed")), guardReport: .clean)
    }

    static func failing(_ error: ActionError) -> Script {
        { _, _ throws(ActionError) in throw error }
    }
}

/// A backend whose gesture pauses between its first and second event until the test resumes it.
final class GestureBackend: InputBackend {
    let kind: BackendKind
    let started = Signal()
    let resume = Signal()
    let finished = Signal()
    private let log = Mutex<(events: [String], lateError: ActionError?, releases: [SeatID])>(([], nil, []))

    init(_ kind: BackendKind = .cdp) { self.kind = kind }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        defer { finished.fire() }
        try permit.authorize()
        log.withLock { $0.events.append("down") }
        started.fire()
        await resume.wait()
        do throws(ActionError) {
            try permit.authorize()
            log.withLock { $0.events.append("up") }
        } catch {
            log.withLock { $0.lateError = error }
            throw error
        }
        return Delivery(proof: .verified(Observation("drop observed")), guardReport: .clean)
    }

    func releaseAll(seat: SeatID) async { log.withLock { $0.releases.append(seat) } }

    var events: [String] { log.withLock { $0.events } }
    var lateError: ActionError? { log.withLock { $0.lateError } }
    var releases: [SeatID] { log.withLock { $0.releases } }
}

final class FakeFocus: HumanFocusSource {
    private let window: Mutex<WindowRef?>

    init(_ window: WindowRef?) { self.window = Mutex(window) }

    var humanKeyWindow: WindowRef? { window.withLock { $0 } }
}

struct FixedRisk: RiskClassifier {
    let level: RiskLevel

    func classify(_ intent: Intent, context: OfferContext) async -> RiskLevel { level }
}

struct ApprovingGate: ConfirmationGate {
    func decide(_ request: ConfirmationRequest) async -> ConfirmationAnswer { .approved }
}

struct TakeoverPolicy: GuardPolicy {
    func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? {
        offer.disturbances == [.systemCursor] ? .takeOverPointer : (offer.disturbances.isEmpty ? .verifyOnly : nil)
    }
}

enum Fixture {
    static let humanWindow = WindowRef(pid: 100, windowID: 1)
    static let humanSecondWindow = WindowRef(pid: 100, windowID: 2)
    static let agentWindow = WindowRef(pid: 200, windowID: 10)
    static let otherAgentWindow = WindowRef(pid: 200, windowID: 11)
    static let limits = EngineLimits(actionTimeout: .seconds(5), confirmationTimeout: .seconds(30), releaseTimeout: .seconds(1))

    static func engine(
        _ backends: [any InputBackend],
        focus: WindowRef? = humanWindow,
        clock: FakeClock = FakeClock(),
        classifier: any RiskClassifier = FixedRisk(level: .safe),
        gate: any ConfirmationGate = DenyingConfirmationGate(),
        guardPolicy: any GuardPolicy = VerifyOnlyGuardPolicy()
    ) throws -> SeatEngine {
        SeatEngine(
            backends: backends, humanFocus: FakeFocus(focus), denyList: try LeaseDenyList.bundled(),
            clock: clock, classifier: classifier, gate: gate, guardPolicy: guardPolicy, limits: limits
        )
    }

    static func candidate(_ window: WindowRef, _ bundle: String? = "com.example.editor") -> LeaseCandidate {
        LeaseCandidate(window: window, bundleIdentifier: bundle)
    }

    static func seat(_ engine: SeatEngine, leasing window: WindowRef = agentWindow) async throws -> SeatID {
        let seat = try await engine.openSeat()
        try await engine.lease(candidate(window), for: seat)
        return seat
    }
}
