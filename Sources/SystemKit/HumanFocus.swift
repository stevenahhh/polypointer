import SeatCore
import Synchronization

/// Follows the human's key window through notifications of the workspace and of accessibility.
///
/// Both notifications are sent after the change, with no bound on their delay (see
/// `HumanFocusSource`). From the arrival on, the window is unknown until the new one is
/// identified, and it stays unknown if the app does not answer, if two of its windows look alike
/// or if Accessibility is not granted. A panel that takes keys without activating its app, such as
/// a launcher, sends no such notification and is not seen.
public final class HumanFocusMonitor: HumanFocusSource {
    private struct State {
        var live = HumanFocus.unknown(frontApp: nil)
        var log = HumanFocusLog(.unknown(frontApp: nil))
        var borrowedFrom: WindowRef?
        /// Advances with every notification; an answer for an older one is dropped.
        var generation: UInt64 = 0
        var observation: (any AXObservation)?
        var resolving: Task<Void, Never>?

        var reported: HumanFocus {
            guard let borrowedFrom, live.frontApp == borrowedFrom.pid else { return live }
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

    public func trail(since mark: HumanFocusMark?) -> HumanFocusTrail { state.withLock { $0.log.trail(since: mark) } }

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
        update { state in
            state.borrowedFrom = nil
            return state.live.frontApp.flatMap { restart($0, &state) }
        }
    }

    func appActivated(_ pid: Int32?) {
        update { state in
            if state.live.frontApp != pid { state.observation = nil }
            return if let pid { restart(pid, &state) } else { forget(&state) }
        }
    }

    func processExited(_ pid: Int32) {
        update { state in
            guard state.live.frontApp == pid else { return nil }
            state.observation = nil
            return forget(&state)
        }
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
        update { state in state.live.frontApp == pid ? restart(pid, &state) : nil }
    }

    /// The only way the focus changes, so every change is in the log. `change` returns the outdated
    /// read; it is cancelled after unlocking, because cancelling runs the handlers of whatever it
    /// waits for.
    private func update(_ change: (inout State) -> Task<Void, Never>?) {
        state.withLock { state in
            let outdated = change(&state)
            state.log.record(state.reported)
            return outdated
        }?.cancel()
    }

    private func forget(_ state: inout State) -> Task<Void, Never>? {
        state.generation += 1
        state.live = .unknown(frontApp: nil)
        defer { state.resolving = nil }
        return state.resolving
    }

    private func restart(_ pid: Int32, _ state: inout State) -> Task<Void, Never>? {
        let outdated = forget(&state)
        state.live = .unknown(frontApp: pid)
        let generation = state.generation
        state.resolving = Task.detached { [weak self] in await self?.resolve(pid, generation) }
        return outdated
    }

    private func resolve(_ pid: Int32, _ generation: UInt64) async {
        for delay in [.zero] + Self.retryDelays {
            if delay > .zero, (try? await clock.sleep(until: clock.now + delay)) == nil { return }
            // Any failure leaves the state unknown, which is what the engine must see.
            guard let focus = try? await readFocus(pid) else { continue }
            update { state in
                if state.generation == generation { state.live = focus }
                return nil
            }
            return
        }
    }

    /// Subscribes before it reads, so a change during the read is not missed. Nil when the answer
    /// does not settle where the human is.
    private func readFocus(_ pid: Int32) async throws -> HumanFocus? {
        let accessibility = self.accessibility
        let clock = self.clock
        let changed: @Sendable () -> Void = { [weak self] in self?.windowChanged(in: pid) }
        let read = try await lanes.withTurn(for: pid, until: clock.now + Self.turnTimeout, whenHung: .wait) { turn in
            if state.withLock({ $0.live.frontApp == pid && $0.observation == nil }) {
                let observation = try await turn.call(until: clock.now + Self.callTimeout) {
                    try accessibility.observeFocus(pid: pid, changed)
                }
                state.withLock { state in
                    if state.live.frontApp == pid { state.observation = observation }
                }
            }
            return try await turn.call(until: clock.now + Self.callTimeout) { try accessibility.focusedWindow(pid: pid) }
        }
        guard let read else {
            // Some apps name no window although one is key, so an app with a window on screen is unknown.
            let hasWindow = try catalog.windows().contains { $0.window.pid == pid && $0.isOnScreen }
            return hasWindow ? nil : .noKeyWindow(frontApp: pid)
        }
        guard case .one(let window) = try catalog.match(read, pid: pid) else { return nil }
        return .window(window)
    }
}
