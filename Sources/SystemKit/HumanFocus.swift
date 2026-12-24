import SeatCore
import Synchronization

/// Follows the human's key window through notifications of the workspace and of accessibility.
///
/// Both notifications are sent after the change, with no bound on their delay (see
/// `HumanFocusSource`). From the arrival on, the window is unknown until the new one is
/// identified, and it stays unknown if the app does not answer, if two of its windows look alike
/// or if Accessibility is not granted. A panel that takes keys without activating its app, such as
/// a launcher, sends no such notification and is not seen.
///
/// Windows are told apart by frame and title. When a window of the app in front moves, or changes
/// its size or title, the answer is checked again, and a known window becomes unknown unless that
/// one check confirms it. The key window is on screen, so no other window is ever the answer.
///
/// What stays open: app and window server can disagree about frames for a whole check, because one
/// of them reports a move late. If titles do not tell the windows apart, another window is then
/// reported although it is the wrong one: one that has the old frame of the key window but is
/// missing from what the app shows, or one that traded places with it, even if the app shows both.
/// This lasts until the check after the notification of the move has finished, and the check waits
/// for the lane of the app. If the app sends no such notification, or the window server was the
/// late side, it lasts until the next change.
public final class HumanFocusMonitor: HumanFocusSource {
    private struct State {
        var live = HumanFocus.unknown(frontApp: nil)
        var log = HumanFocusLog(.unknown(frontApp: nil))
        var borrowedFrom: WindowRef?
        /// What is reported while an approved takeover of the pointer runs.
        var beforeTakeover: HumanFocus?
        /// Advances with every new search for the window; the answer of an older one is dropped.
        var generation: UInt64 = 0
        /// Of the app in front.
        var observations: [any AXObservation] = []
        /// Closes of its windows, observed only while the key window is unknown.
        var closeObservations: [any AXObservation] = []
        var resolving: Task<Void, Never>?
        var isReading = false
        /// A window changed since the app was asked, so the answer alone does not settle anything.
        var changedDuringRead = false

        var reported: HumanFocus {
            if let beforeTakeover { return beforeTakeover }
            guard let borrowedFrom, live.frontApp == borrowedFrom.pid else { return live }
            return .window(borrowedFrom)
        }
    }

    private struct Answer: Sendable {
        /// Nil when the answers of the app do not settle where the human is.
        let focus: HumanFocus?
        let closeObservations: [any AXObservation]
    }

    private enum ReadEnd { case settled, unsettled, changed, outdated }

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

    /// Called by the guard when a takeover of the pointer starts that the human approved. Its clicks can
    /// bring the target to the front, which is not the human going there. So until `endTakeover` the
    /// focus is reported as it is now. The guard ends the takeover at the first input of the human, so
    /// nothing that they do themselves is hidden. False during another takeover or a borrow.
    public func beginTakeover() -> Bool {
        state.withLock { state in
            guard state.beforeTakeover == nil, state.borrowedFrom == nil else { return false }
            state.beforeTakeover = state.live
            return true
        }
    }

    /// Returns whether the focus is still where it was, as far as notifications have arrived. It is
    /// unknown until it has been read again, because the last one may be about the takeover.
    @discardableResult public func endTakeover() -> Bool {
        var stayed = true
        update { state in
            guard let before = state.beforeTakeover else { return nil }
            stayed = state.live == before
            state.beforeTakeover = nil
            return state.live.frontApp.flatMap { restart($0, &state) }
        }
        return stayed
    }

    func appActivated(_ pid: Int32?) {
        // Some apps have the process identifier -1, which names none.
        let pid = pid.flatMap { $0 > 0 ? $0 : nil }
        update { state in
            if state.live.frontApp != pid { state.observations = [] }
            return if let pid { restart(pid, &state) } else { forget(&state) }
        }
    }

    func processExited(_ pid: Int32) {
        update { state in
            guard state.live.frontApp == pid else { return nil }
            state.observations = []
            return forget(&state)
        }
    }

    /// Another Space came up. Windows appear on screen and leave it then, which no app reports.
    func spaceChanged() {
        if let pid = state.withLock({ $0.live.frontApp }) { layoutChanged(in: pid) }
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

    private func focusChanged(in pid: Int32) {
        update { state in state.live.frontApp == pid ? restart(pid, &state) : nil }
    }

    /// A read in progress is marked instead of restarted: a drag sends notifications faster than an
    /// app answers, and restarting for each would postpone every answer to the end of the drag. The
    /// mark cannot hide a change of the focus, because `focusChanged` always restarts.
    private func layoutChanged(in pid: Int32) {
        update { state in
            guard state.live.frontApp == pid else { return nil }
            if state.isReading {
                state.changedDuringRead = true
                return nil
            }
            return search(pid, &state)
        }
    }

    /// The only way the focus changes, so every change is in the log. `change` returns the outdated
    /// search; it is cancelled after unlocking, because cancelling runs the handlers of whatever it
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
        state.closeObservations = []
        state.isReading = false
        defer { state.resolving = nil }
        return state.resolving
    }

    private func restart(_ pid: Int32, _ state: inout State) -> Task<Void, Never>? {
        let outdated = forget(&state)
        state.live = .unknown(frontApp: pid)
        _ = search(pid, &state)
        return outdated
    }

    /// Starts looking for the key window and leaves what is known as it is until the first answer.
    private func search(_ pid: Int32, _ state: inout State) -> Task<Void, Never>? {
        state.generation += 1
        let generation = state.generation
        let outdated = state.resolving
        state.resolving = Task.detached { [weak self] in await self?.resolve(pid, generation) }
        return outdated
    }

    private func resolve(_ pid: Int32, _ generation: UInt64) async {
        let delays = [.zero] + Self.retryDelays
        var attempt = 0
        while attempt < delays.count {
            if attempt > 0, (try? await clock.sleep(until: clock.now + delays[attempt])) == nil { return }
            guard beginRead(generation) else { return }
            // Any failure leaves the state unknown, which is what the engine must see.
            let answer = try? await readFocus(pid, generation)
            switch endRead(answer, pid, generation) {
            case .settled, .outdated: return
            case .changed: attempt = 0
            case .unsettled: attempt += 1
            }
        }
    }

    private func beginRead(_ generation: UInt64) -> Bool {
        state.withLock { state in
            guard state.generation == generation else { return false }
            state.isReading = true
            state.changedDuringRead = false
            return true
        }
    }

    /// Forgets changes from the wait for the lane, where an action of an agent may just have caused
    /// them: an app sends a notification after the change, so the answers that follow include it.
    private func askingApp(_ generation: UInt64) {
        state.withLock { state in
            if state.generation == generation { state.changedDuringRead = false }
        }
    }

    private func endRead(_ answer: Answer?, _ pid: Int32, _ generation: UInt64) -> ReadEnd {
        var end = ReadEnd.outdated
        update { state in
            guard state.generation == generation else { return nil }
            state.isReading = false
            if let focus = answer?.focus, !state.changedDuringRead || focus == state.live {
                state.live = focus
                state.closeObservations = []
                end = state.changedDuringRead ? .changed : .settled
            } else {
                state.live = .unknown(frontApp: pid)
                state.closeObservations = answer?.closeObservations ?? []
                end = state.changedDuringRead ? .changed : .unsettled
            }
            return nil
        }
        return end
    }

    /// Subscribes before it reads, so a change during the read is not missed.
    private func readFocus(_ pid: Int32, _ generation: UInt64) async throws -> Answer {
        let accessibility = self.accessibility
        let catalog = self.catalog
        let clock = self.clock
        let focusChanged: @Sendable () -> Void = { [weak self] in self?.focusChanged(in: pid) }
        let layoutChanged: @Sendable () -> Void = { [weak self] in self?.layoutChanged(in: pid) }
        return try await lanes.withTurn(for: pid, until: clock.now + Self.turnTimeout, whenHung: .wait) { turn in
            if state.withLock({ $0.live.frontApp == pid && $0.observations.isEmpty }) {
                let observations = try await turn.call(until: clock.now + Self.callTimeout) {
                    [
                        try accessibility.observeFocus(pid: pid, focusChanged),
                        try accessibility.observeLayout(pid: pid, layoutChanged),
                    ]
                }
                state.withLock { state in
                    if state.live.frontApp == pid { state.observations = observations }
                }
            }
            return try await turn.call(until: clock.now + Self.callTimeout) { [self] in
                askingApp(generation)
                let (focus, shown) = try catalog.focus(of: pid)
                guard focus == nil else { return Answer(focus: focus, closeObservations: []) }
                // The close of a look-alike can settle it. One that is gone already cannot be
                // observed; the next attempt sees that.
                let closes = shown.compactMap { try? accessibility.observeClose(of: $0, pid: pid, layoutChanged) }
                return Answer(focus: nil, closeObservations: closes)
            }
        }
    }
}
