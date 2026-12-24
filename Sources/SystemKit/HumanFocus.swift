import SeatCore
import Synchronization

/// What is known about the window that receives the human's keys.
public enum HumanFocus: Hashable, Sendable {
    case window(WindowRef)
    /// This app is in front, but which of its windows is key is not known.
    case app(Int32)
    case unknown

    /// Whether keys of the human may be going to `window`. Unknown counts as yes.
    public func mayBeKey(_ window: WindowRef) -> Bool {
        switch self {
        case .window(let key): key == window
        case .app(let pid): pid == window.pid
        case .unknown: true
        }
    }

    var pid: Int32? {
        switch self {
        case .window(let window): window.pid
        case .app(let pid): pid
        case .unknown: nil
        }
    }
}

/// Follows the human's key window through notifications of the workspace and of accessibility.
///
/// What public APIs cannot give: both notifications are sent after the change and arrive
/// asynchronously, so nothing guarantees that one arrives before the human's next key reaches the
/// new window. From the arrival on, the old window is never reported again: the state is `.app`
/// until the new window is identified, and it stays there if the app does not answer, if two of
/// its windows look alike or if Accessibility is not granted. A panel that takes keys without
/// activating its app, such as a launcher, sends no such notification and is not seen.
///
/// Unknown focus needs `UnknownFocusPolicy` in the engine: `humanKeyWindow` alone cannot express
/// it, and the engine reads nil as "the human is in another app".
public final class HumanFocusMonitor: HumanFocusSource {
    private struct State {
        var live = HumanFocus.unknown
        var lastKnownPID: Int32?
        var borrowedFrom: WindowRef?
        /// Advances with every notification; an answer for an older one is dropped.
        var generation: UInt64 = 0
        var observation: (any AXObservation)?
        var resolving: Task<Void, Never>?

        var reported: HumanFocus {
            guard let borrowedFrom, live.pid == borrowedFrom.pid else { return live }
            return .window(borrowedFrom)
        }
    }

    private static let turnTimeout = Duration.seconds(60)
    private static let callTimeout = Duration.seconds(1)
    /// An app that is still launching answers no accessibility call and sends no notification
    /// later, so an unanswered question is asked again a few times and then left unknown.
    static let retryDelays: [Duration] = [.milliseconds(100), .milliseconds(500), .seconds(3), .seconds(10)]

    private let accessibility: any AccessibilitySystem
    private let catalog: WindowCatalog
    private let lanes: ProcessLanes
    private let clock: any EngineClock
    private let state = Mutex(State())

    init(accessibility: any AccessibilitySystem, catalog: WindowCatalog, lanes: ProcessLanes, clock: any EngineClock) {
        self.accessibility = accessibility
        self.catalog = catalog
        self.lanes = lanes
        self.clock = clock
    }

    public var focus: HumanFocus { state.withLock { $0.reported } }

    /// The key window, or a stand-in while it is unknown. The engine asks its guard policy again
    /// during a gesture only when the proximity of the target changes, so the stand-in gives the
    /// windows that may be key another proximity than the last known focus gave them: nil when
    /// the app in front is still the same, window 0 of the app when it is a new one.
    public var humanKeyWindow: WindowRef? {
        state.withLock { state in
            switch state.reported {
            case .window(let window): window
            case .app(let pid): pid == state.lastKnownPID ? nil : WindowRef(pid: pid, windowID: 0)
            case .unknown: nil
            }
        }
    }

    /// Called by the guard before it borrows key focus inside the human's app. Until
    /// `endBorrow` the returned window is reported as the human's, unless another app comes to
    /// the front. Nil, with no borrow started, when the human's window is not known.
    public func beginBorrow() -> WindowRef? {
        state.withLock { state in
            guard state.borrowedFrom == nil, case .window(let window) = state.live else { return nil }
            state.borrowedFrom = window
            return window
        }
    }

    /// The focus is unknown until it has been read again, because the last notification may still
    /// name the borrowed window.
    public func endBorrow() {
        state.withLock { state in
            state.borrowedFrom = nil
            return state.live.pid.flatMap { restart($0, &state) }
        }?.cancel()
    }

    func appActivated(_ pid: Int32?) {
        state.withLock { state in
            if state.live.pid != pid { state.observation = nil }
            return if let pid { restart(pid, &state) } else { forget(&state) }
        }?.cancel()
    }

    func processExited(_ pid: Int32) {
        state.withLock { state -> Task<Void, Never>? in
            guard state.live.pid == pid else { return nil }
            state.observation = nil
            return forget(&state)
        }?.cancel()
    }

    /// Returns when the latest notification has been answered or given up on. For tests.
    func settled() async {
        var generation: UInt64?
        while true {
            let (current, task) = state.withLock { ($0.generation, $0.resolving) }
            guard current != generation else { return }
            generation = current
            await task?.value
        }
    }

    private func windowChanged(in pid: Int32) {
        state.withLock { state in
            state.live.pid == pid ? restart(pid, &state) : nil
        }?.cancel()
    }

    /// Returns the outdated read. Cancel it after unlocking, because cancelling runs the handlers
    /// of whatever it waits for.
    private func forget(_ state: inout State) -> Task<Void, Never>? {
        state.generation += 1
        state.live = .unknown
        defer { state.resolving = nil }
        return state.resolving
    }

    private func restart(_ pid: Int32, _ state: inout State) -> Task<Void, Never>? {
        let outdated = forget(&state)
        state.live = .app(pid)
        let generation = state.generation
        state.resolving = Task.detached { [weak self] in await self?.resolve(pid, generation) }
        return outdated
    }

    private func resolve(_ pid: Int32, _ generation: UInt64) async {
        for delay in [.zero] + Self.retryDelays {
            if delay > .zero, (try? await clock.sleep(until: clock.now + delay)) == nil { return }
            // Any failure leaves the state unknown, which is what the engine must see.
            guard let window = try? await readKeyWindow(pid) else { continue }
            state.withLock { state in
                guard state.generation == generation else { return }
                state.live = .window(window)
                state.lastKnownPID = pid
            }
            return
        }
    }

    /// Subscribes before it reads, so a change during the read is not missed.
    private func readKeyWindow(_ pid: Int32) async throws -> WindowRef? {
        let accessibility = self.accessibility
        let clock = self.clock
        let changed: @Sendable () -> Void = { [weak self] in self?.windowChanged(in: pid) }
        let read = try await lanes.withTurn(for: pid, until: clock.now + Self.turnTimeout, whenHung: .wait) { turn in
            if state.withLock({ $0.live.pid == pid && $0.observation == nil }) {
                let observation = try await turn.call(until: clock.now + Self.callTimeout) {
                    try accessibility.observeFocus(pid: pid, changed)
                }
                state.withLock { state in
                    if state.live.pid == pid { state.observation = observation }
                }
            }
            return try await turn.call(until: clock.now + Self.callTimeout) { try accessibility.focusedWindow(pid: pid) }
        }
        guard case .one(let window) = try catalog.match(read, pid: pid) else { return nil }
        return window
    }
}

/// Refuses every action on a window that may be receiving the human's keys, and leaves all other
/// decisions to `base`. The engine must run with it, or unknown focus counts as harmless.
public struct UnknownFocusPolicy: GuardPolicy {
    private let base: any GuardPolicy
    private let monitor: HumanFocusMonitor

    public init(base: any GuardPolicy, monitor: HumanFocusMonitor) {
        self.base = base
        self.monitor = monitor
    }

    public func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? {
        monitor.focus.mayBeKey(context.window) ? nil : base.plan(for: offer, context: context)
    }
}
