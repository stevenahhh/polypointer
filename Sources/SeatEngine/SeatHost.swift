import SeatCore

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

/// The host app's handle. Only it can stop every seat and resume them; hand `engine` to the
/// MCP host and keep this object in the app.
public final class SeatHost: Sendable {
    public let engine: SeatEngine

    /// `session` says why nobody may act right now, or nil. The engine asks it before every action and
    /// stops everyone if it gets an answer. It must return at once.
    public init(
        backends: [any InputBackend],
        humanFocus: any HumanFocusSource,
        denyList: LeaseDenyList,
        clock: any EngineClock = SystemEngineClock(),
        classifier: any RiskClassifier = IntentRiskClassifier(),
        gate: any ConfirmationGate = DenyingConfirmationGate(),
        guardPolicy: any GuardPolicy = VerifyOnlyGuardPolicy(),
        limits: EngineLimits = EngineLimits(),
        tabs: (any TabSource)? = nil,
        session: @escaping @Sendable () -> StopCause? = { nil }
    ) {
        engine = SeatEngine(
            backends: backends, humanFocus: humanFocus, denyList: denyList, clock: clock,
            classifier: classifier, gate: gate, guardPolicy: guardPolicy, limits: limits, tabs: tabs, session: session
        )
    }

    /// Ends every action in flight and starts no new one until `resume`. The next event of every action is
    /// refused before this waits for the engine, which may be stuck.
    public func stopAll(for cause: StopCause) async { await beginStop(for: cause).value }

    /// The same for a caller that cannot wait: every permit is void when this returns.
    @discardableResult
    public func beginStop(for cause: StopCause) -> Task<Void, Never> {
        let epoch = engine.stopEpoch.request(cause)
        return Task.detached(priority: .userInitiated) { [engine] in await engine.stop(for: cause, epoch: epoch) }
    }

    public func stopAll() async { await stopAll(for: .humanStop) }

    /// For showing a stop before the engine tells of it: why agents are stopped, if a snapshot with this
    /// `stopEpoch` is older than the last stop. It is the cause that the next snapshot names, the first since the last resume. Answers at once, on any thread, also while the engine is stuck.
    public func unseenStop(since epoch: UInt64) -> StopCause? { engine.stopEpoch.unseen(since: epoch) }

    /// `epoch` is the `stopEpoch` that was seen when the human decided. Refused when anybody stopped after it, so a
    /// stop is final when its call returns, whatever was sent before it.
    public func resume(since epoch: UInt64) async { await engine.resume(since: epoch) }

    /// For a caller that knows of no other one who stops.
    public func resume() async { await resume(since: engine.stopEpoch.current) }

    /// Only for a process that ends while the engine does not answer, for example because a backend blocks
    /// it: every backend is asked directly to release what it holds. The engine must not be used
    /// afterwards. This has no limit of its own.
    public func releaseAtOnce() async { await engine.releaseAtOnce() }

    /// The engine's state, taken in one step, so its parts agree with each other.
    public func snapshot() async -> EngineSnapshot { await engine.snapshot() }

    /// Call this when the app of a leased window says something new about itself, for example another
    /// bundle identifier. If the deny list denies the app as it is now, the lease ends: its action
    /// stops with `leaseDenied`, input is released, and a window whose input was not confirmed
    /// released stays out of leasing. Returns false when there was no such lease, or it is ending
    /// already; otherwise returns after the release, also if the window closed meanwhile. A seat that
    /// closes meanwhile releases by itself. This can then return before that release is over, but the
    /// window stays with the closing seat until it is.
    @discardableResult
    public func endLeaseIfDenied(_ candidate: LeaseCandidate) async -> Bool { await engine.endLeaseIfDenied(candidate) }
}
