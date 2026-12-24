import SeatCore
import SeatEngine
import Synchronization

/// Holds callers while it is closed.
final class Gate: Sendable {
    private let state = Mutex<(isOpen: Bool, waiters: [CheckedContinuation<Void, Never>])>((true, []))

    func close() { state.withLock { $0.isOpen = false } }

    func open() {
        let waiters = state.withLock { state in
            state.isOpen = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func pass() async {
        await withCheckedContinuation { continuation in
            let isOpen = state.withLock { state in
                if !state.isOpen { state.waiters.append(continuation) }
                return state.isOpen
            }
            if isOpen { continuation.resume() }
        }
    }
}

/// Posts one event, waits at `action`, then succeeds or fails. Its release waits at `release`.
final class GatedBackend: InputBackend {
    let kind = BackendKind.cdp
    let started = Counter()
    let releaseEntered = Counter()
    let action = Gate()
    let release = Gate()
    let fails = Mutex(false)

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        try permit.authorize(texts: .compared)
        started.add()
        await action.pass()
        if fails.withLock({ $0 }) { throw .dispatchedUnverified(Observation("no answer")) }
        return Delivery(proof: .verified(Observation("clicked")), guardReport: .clean)
    }

    func releaseAll(seat: SeatID) async {
        releaseEntered.add()
        await release.pass()
    }
}

private struct SafeRisk: RiskClassifier {
    func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment { RiskAssessment(level: .safe) }
}

/// The real engine.
struct Rig: Sendable {
    let clock = FakeClock()
    let backend = GatedBackend()
    let host: SeatHost

    init() throws {
        host = SeatHost(backends: [backend], humanFocus: NoFocus(), denyList: try .bundled(), clock: clock, classifier: SafeRisk())
    }

    func open() async throws -> SeatID { try await host.engine.openSeat() }

    func lease(_ seat: SeatID, _ window: SeatCore.WindowRef = Fixture.window) async throws {
        try await host.engine.lease(LeaseCandidate(window: window, bundleIdentifier: "com.example.editor"), for: seat)
    }

    func start(_ seat: SeatID) -> Task<ActionReceipt, Never> {
        Task { await host.engine.perform(.click(.point(WindowPoint(x: 1, y: 1))), seat: seat) }
    }

    /// Runs `operation` while time passes, so nothing in it waits for a deadline forever.
    func passingTime(_ operation: @escaping @Sendable () async -> Void) async throws {
        let done = Counter()
        let task = Task {
            await operation()
            done.add()
        }
        try await within {
            while done.count == 0 {
                clock.advance(by: .milliseconds(500))
                await Task.yield()
            }
            await task.value
        }
    }

    /// More events than the engine keeps for a slow reader, from a seat it does not know.
    func flood() async throws {
        try await within {
            for _ in 0..<300 { _ = await start(Fixture.seat(7)).value }
        }
    }
}
