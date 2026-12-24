import SeatCore
@testable import SeatEngine

enum Fixture {
    static let humanWindow = WindowRef(pid: 100, windowID: 1)
    static let humanSecondWindow = WindowRef(pid: 100, windowID: 2)
    static let agentWindow = WindowRef(pid: 200, windowID: 10)
    static let otherAgentWindow = WindowRef(pid: 200, windowID: 11)
    static let limits = EngineLimits(actionTimeout: .seconds(5), confirmationTimeout: .seconds(30), releaseTimeout: .seconds(1))
    static let click = Intent.click(.point(WindowPoint(x: 10, y: 20)))
    static let pointerDrag = Intent.drag(from: .point(WindowPoint(x: 1, y: 1)), to: .point(WindowPoint(x: 9, y: 9)), kind: .pointer)
    /// What `FakeBackend.verified` leads to.
    static let verifiedClick = ActionReceipt.Outcome.done(Observation("element state changed"))

    static func candidate(
        _ window: WindowRef, _ bundle: String? = "com.example.editor", identity: UInt64? = nil
    ) -> LeaseCandidate {
        LeaseCandidate(window: window, bundleIdentifier: bundle, identity: identity)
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
        clock: FakeClock = FakeClock(),
        tabs: (any TabSource)? = nil,
        session: @escaping @Sendable () -> StopCause? = { nil }
    ) throws {
        self.focus = focus
        self.clock = clock
        host = SeatHost(
            backends: backends, humanFocus: self.focus, denyList: try LeaseDenyList.bundled(), clock: clock,
            classifier: classifier, gate: gate, guardPolicy: guardPolicy, limits: Fixture.limits, tabs: tabs, session: session
        )
    }

    var engine: SeatEngine { host.engine }

    func open() async throws -> SeatID { try await within { try await engine.openSeat() } }

    func lease(
        _ window: WindowRef, _ bundle: String? = "com.example.editor", identity: UInt64? = nil, for seat: SeatID
    ) async throws {
        try await within { try await engine.lease(Fixture.candidate(window, bundle, identity: identity), for: seat) }
    }

    func seat(leasing window: WindowRef = Fixture.agentWindow, identity: UInt64? = nil) async throws -> SeatID {
        let seat = try await open()
        try await lease(window, identity: identity, for: seat)
        return seat
    }

    func perform(_ intent: Intent, _ seat: SeatID, risk: RiskLevel = .safe) async throws -> ActionReceipt {
        try await within { await engine.perform(intent, seat: seat, declaredRisk: risk) }
    }

    func start(_ intent: Intent, _ seat: SeatID) -> Task<ActionReceipt, any Error> {
        Task { try await perform(intent, seat) }
    }

    func close(_ seat: SeatID) async throws -> SeatClosure { try await within { await engine.closeSeat(seat) } }

    func stop() async throws { try await within { await host.stopAll() } }

    func resume() async throws { try await within { await host.resume() } }

    func windowClosed(_ window: WindowRef) async throws { try await within { await engine.windowClosed(window) } }

    /// Returns when a release that ran on after its limit has returned.
    func vacated(_ events: AsyncStream<CursorUpdate>) async throws -> CursorEvent? {
        try await within { await events.first { if case .vacated = $0.event { true } else { false } }?.event }
    }

    func leased(_ seat: SeatID) async throws -> WindowRef? { try await within { await engine.leasedWindow(for: seat) } }
}
