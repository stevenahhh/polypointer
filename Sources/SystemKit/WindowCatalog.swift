import SeatCore
import Synchronization

public enum WindowCatalogError: Error, Hashable, Sendable {
    /// The window server gave no list. This says nothing about any window being closed.
    case listUnavailable
}

public enum WindowWatch: Hashable, Sendable {
    /// `closedWindows` reports the close when it happens, or `lostWatches` that it no longer will.
    case watching
    case closed
    /// The window cannot be told apart from another one of its process.
    case ambiguous
    /// The window is open, but a tab that is not selected, so accessibility does not show it. Watch it
    /// again once it is on screen.
    case unselectedTab
    /// Accessibility did not answer, does not show the window, or the window kept changing. The
    /// close is reported only by a later `windows()` call or when the process exits.
    case unavailable
}

/// The windows of other processes, and the news that one closed.
///
/// A `WindowRef` is only a pair of numbers that the system may reuse. The catalog reports the old
/// window closed before it lists a new one under the same numbers: always when the process start
/// time differs, and within one process whenever the close was seen by a watch or a listing.
public final class WindowCatalog: Sendable {
    private struct Entry {
        var info: WindowInfo
        /// The last start that a listing named; `info` may come from one that named none.
        var processStart: ProcessStart?
        /// Distinguishes two windows that used the same `WindowRef` one after the other.
        let incarnation: UInt64
        /// Every element that a match took for the watched window, the latest last. An earlier one is
        /// kept, because the later match can be the wrong one.
        var followed: [Followed] = []
        var resizes = 0
        /// The element of the last match, taken while the window was shown. It goes on answering when another
        /// Space is shown, though the app then does not name it. Dropped with the entry, when the window server
        /// stops listing the window or its process ends.
        var shown: AXElement?
        /// Set while it is open whether the window still exists.
        var recheck: Recheck?

        /// False when a recheck is running already; that one then starts over.
        mutating func beginRecheck() -> Bool {
            let isFirst = recheck == nil
            recheck = Recheck(mustStartOver: !isFirst)
            return isFirst
        }
    }

    private struct Followed: Sendable {
        let element: AXElement
        /// Nil until the subscription is made.
        var observation: (any AXObservation)?
        var resizeObservation: (any AXObservation)?
    }

    private struct Recheck {
        /// There was a new reason since the current round began, which that round may have missed.
        let mustStartOver: Bool
    }

    private struct State {
        var entries: [WindowRef: Entry] = [:]
        var nextIncarnation: UInt64 = 0
        var identities: [WindowRef: Identity] = [:]
        var nextIdentity: UInt64 = 0
        /// The round of `learn` that runs now.
        var learning: Task<Void, Never>?

        /// Only a listing tells that a window is gone: an app can keep one that closed, and it stays listed.
        mutating func identify(_ listed: [WindowInfo]) {
            let known = identities
            identities = [:]
            for info in listed {
                var identity = known[info.window]
                if let start = identity?.processStart, let now = info.processStart, start != now { identity = nil }
                if identity == nil {
                    nextIdentity += 1
                    identity = Identity(number: nextIdentity)
                }
                if let start = info.processStart { identity?.processStart = start }
                identities[info.window] = identity
            }
        }
    }

    private struct Identity {
        let number: UInt64
        var processStart: ProcessStart?
    }

    private struct TooManyElements: Error {}

    private static let watchTimeout = Duration.seconds(2)
    /// An ordinary window needs one or two. An app that keeps replacing the element of a window ends
    /// the watch with `lostWatches` instead of dropping an element that may be the right one.
    static let maxFollowed = 4
    /// What a round of `learn` asks of the apps: how long each gets to answer, and how many apps and windows of one app.
    static let learnTimeout = Duration.seconds(1)
    static let maxLearnedApps = 16
    static let maxLearnedWindows = 8
    /// How long `watch` waits before it asks again when a window changed during the comparison.
    static let watchRetryDelays: [Duration] = [.milliseconds(100), .milliseconds(500)]

    /// Every closed window once, for `SeatEngine.windowClosed`. It supports one consumer.
    public let closedWindows: AsyncStream<WindowRef>
    private let closed: AsyncStream<WindowRef>.Continuation
    /// Windows that may still be open but whose watch ended, because it followed another window or
    /// the window has no element any more. From here on their close is reported as after
    /// `WindowWatch.unavailable`. It supports one consumer.
    public let lostWatches: AsyncStream<WindowRef>
    private let lost: AsyncStream<WindowRef>.Continuation
    private let server: any WindowServer
    let accessibility: any AccessibilitySystem
    let lanes: ProcessLanes
    let clock: any EngineClock
    private let state = Mutex(State())
    /// Windows whose element the app reported as gone, until that is settled. Kept apart from `state`, whose lock is
    /// held during every listing. One that closed stays until its numbers are used again.
    private let reportedCloses = Mutex<Set<WindowRef>>([])

    init(server: any WindowServer, accessibility: any AccessibilitySystem, lanes: ProcessLanes, clock: any EngineClock) {
        self.server = server
        self.accessibility = accessibility
        self.lanes = lanes
        self.clock = clock
        (closedWindows, closed) = AsyncStream.makeStream(of: WindowRef.self, bufferingPolicy: .unbounded)
        (lostWatches, lost) = AsyncStream.makeStream(of: WindowRef.self, bufferingPolicy: .unbounded)
    }

    /// The windows now, on every Space and including minimized ones.
    @discardableResult
    public func windows() throws(WindowCatalogError) -> [WindowInfo] {
        // Listed under the lock, so an older list can never be applied after a newer one.
        try state.withLock { state throws(WindowCatalogError) in
            guard let listed = server.windows() else { throw .listUnavailable }
            state.identify(listed)
            let present = Set(listed.map(\.window))
            for window in Array(state.entries.keys) where !present.contains(window) { close(window, in: &state) }
            for info in listed {
                let known = state.entries[info.window]?.processStart
                if let known, let now = info.processStart, known != now { close(info.window, in: &state) }
                if state.entries[info.window] == nil {
                    reportedCloses.withLock { _ = $0.remove(info.window) }
                    state.nextIncarnation += 1
                    state.entries[info.window] = Entry(info: info, incarnation: state.nextIncarnation)
                } else {
                    state.entries[info.window]?.info = info
                }
                state.entries[info.window]?.processStart = info.processStart ?? known
            }
            return listed
        }
    }

    /// The same number for as long as every list has the window, also when it closed and its app keeps it. Another
    /// one after a list without it, or when its process ended. The element cannot tell this: a hidden window has
    /// none, and some apps replace it.
    public func identity(of window: WindowRef) -> UInt64? { state.withLock { $0.identities[window]?.number } }

    /// Finds the accessibility window that shows `window`. It blocks on calls into the process, so
    /// run it inside a turn on the lane of that process. Throws when the app or the window server
    /// gives no answer. A match counts only if the app says the same before and after the listing,
    /// and a window that is not on screen matches only one that is minimized or whose app is hidden.
    /// For a watched window the answer is `changed` while it is rechecked whether it closed. It is
    /// `changed` too when the window is on screen and no window of the app fits, as while it opens; for a
    /// window that its app never names this does not end.
    /// `notFound` does not say that the window closed: an unselected tab, of which `isUnselectedTab`
    /// knows, and a window on another Space give it too. Tabs that may have one title are
    /// ambiguous: which of them is on screen does not tell, because app and window server can disagree
    /// about that right after a switch.
    ///
    /// What stays open: app and window server disagree about frames for as long as the match takes,
    /// because one of them reports a move late. Then the element can belong to another window that
    /// has, or had, the frame of `window`: one that moved away while the app does not show `window`,
    /// or one that traded places with it, even if the app shows both. Titles that differ rule this
    /// out. The frame of the element looks right until the late side has caught up. A window that
    /// replaced a closed one is also matched if the window server goes on listing the closed one on
    /// screen after the recheck.
    public func match(_ window: WindowRef) throws -> WindowMatch<AXWindow> {
        let (found, shown) = try find(window)
        guard case .one(let one) = found else { return found }
        guard isTrusted(one, as: window, among: shown) else { return .changed }
        state.withLock { $0.entries[window]?.shown = one.element }
        return found
    }

    /// Matches the windows on screen in the background, so that each is known once another Space is shown: only then
    /// does the app stop naming it. A round asks every app on its own lane and gives up on one that does not answer in
    /// time, so none waits for another. Only one round runs; asking again meanwhile returns it.
    @discardableResult
    public func learn() -> Task<Void, Never> {
        state.withLock { held in
            if let running = held.learning { return running }
            let round = Task.detached { [self] in
                await learnRound()
                state.withLock { $0.learning = nil }
            }
            held.learning = round
            return round
        }
    }

    private func learnRound() async {
        guard let listed = try? windows() else { return }
        let shown = Dictionary(grouping: listed.filter { $0.layer == 0 && $0.isOnScreen }, by: { $0.window.pid })
        await withTaskGroup(of: Void.self) { group in
            for (pid, infos) in shown.prefix(Self.maxLearnedApps) {
                let windows = infos.prefix(Self.maxLearnedWindows).map(\.window)
                group.addTask { [self] in await learn(windows, of: pid) }
            }
        }
    }

    private func learn(_ windows: [WindowRef], of pid: Int32) async {
        let deadline = clock.now + Self.learnTimeout
        _ = try? await lanes.withTurn(for: pid, until: deadline) { turn in
            try await turn.call(until: deadline) { [self] in for window in windows { _ = try? match(window) } }
        }
    }

    /// Whether the window server lists the window off screen and no match ever found it on screen. Nothing can be
    /// read in it until the person shows it once.
    public func isWaitingToBeShown(_ window: WindowRef) -> Bool {
        state.withLock { state in state.entries[window].map { $0.info.layer == 0 && !$0.info.isOnScreen && $0.shown == nil } ?? false }
    }

    /// The app names only the windows of the Space on screen, so a window that is listed, off screen and not named is on
    /// another Space, or minimized, or a tab that is not selected, or closed but kept. The element that matched it while
    /// it was shown is its match if it still answers, is still a window of the process, is not one of those `named` and
    /// agrees with the window server about title and frame. What could be another tab, a minimized window or a second
    /// window with the same title and frame is left as it is: not found, or ambiguous.
    func rememberedMatch(of window: WindowRef, in listed: [WindowInfo], notNamed named: [AXWindow]) -> WindowMatch<AXWindow> {
        guard let info = listed.first(where: { $0.window == window }), info.layer == 0, !info.isOnScreen,
              !Self.mayBeTab(info, among: listed), let element = state.withLock({ $0.entries[window]?.shown }),
              !named.contains(where: { $0.element == element }),
              let now = try? accessibility.window(of: element, pid: window.pid), WindowMatching.fits(now, info),
              !accessibility.isPutAway(now, pid: window.pid)
        else { return .notFound }
        let isShared = listed.contains {
            $0.window.pid == window.pid && $0.window != window && $0.layer == 0 && WindowMatching.fits(now, $0)
        }
        return isShared ? .ambiguous : .one(now)
    }

    /// Compares a match with what the watch follows. Another element than before means that the watch
    /// was wrong, so the new one is followed too. But if the app no longer shows the element followed
    /// so far, the window may have closed and the new element may belong to its successor.
    private func isTrusted(_ found: AXWindow, as window: WindowRef, among shown: [AXWindow]) -> Bool {
        let (isTrusted, stranger) = state.withLock { state -> (Bool, UInt64?) in
            guard let entry = state.entries[window], entry.recheck == nil else { return (false, nil) }
            guard let latest = entry.followed.last?.element, latest != found.element else { return (true, nil) }
            return (shown.contains { $0.element == latest }, entry.incarnation)
        }
        guard let incarnation = stranger else { return isTrusted }
        if isTrusted, (try? follow(found, as: window, incarnation: incarnation)) != nil {
            return change(window, incarnation) { $0.recheck == nil } ?? false
        }
        if change(window, incarnation, { $0.beginRecheck() }) == true {
            recheck(window, incarnation: incarnation)
        }
        return false
    }

    /// Reports the close of `window` as it happens. Call it after leasing: a window that closed
    /// before or during the call returns `closed`, so no close falls between the two.
    public func watch(_ window: WindowRef) async throws(WindowCatalogError) -> WindowWatch {
        try windows()
        guard let incarnation = state.withLock({ $0.entries[window]?.incarnation }) else { return .closed }
        let deadline = clock.now + Self.watchTimeout
        var found = await subscribe(to: window, incarnation: incarnation, until: deadline)
        for delay in Self.watchRetryDelays {
            guard case .changed = found, (try? await clock.sleep(until: clock.now + delay)) != nil else { break }
            found = await subscribe(to: window, incarnation: incarnation, until: deadline)
        }
        try windows()
        let isWatched = if case .one = found { true } else { false }
        let isTab = isWatched ? false : await isUnselectedTab(window)
        return state.withLock { state in
            guard state.entries[window]?.incarnation == incarnation else { return .closed }
            switch found {
            case .one: return .watching
            case _ where isTab: return .unselectedTab
            case .ambiguous: return .ambiguous
            case .notFound, .changed: return .unavailable
            }
        }
    }

    /// How often the app has reported a new size of `window` since it is watched. Always 0 for a window that is
    /// not watched or whose app does not report it, and a report can come late, so an equal count proves nothing.
    public func resizes(of window: WindowRef) -> Int { state.withLock { $0.entries[window]?.resizes ?? 0 } }

    /// Whether the app reported that the element of a watched window is gone, or shows another one for it, and it
    /// is still open whether the window closed. True also when the window is not known any more.
    public func mayBeClosed(_ window: WindowRef) -> Bool {
        isCloseReported(window) || state.withLock { state in state.entries[window].map { $0.recheck != nil } ?? true }
    }

    /// Only the report itself, without waiting for a listing that runs.
    public func isCloseReported(_ window: WindowRef) -> Bool { reportedCloses.withLock { $0.contains(window) } }

    private func subscribe(
        to window: WindowRef, incarnation: UInt64, until deadline: Moment
    ) async -> WindowMatch<Void> {
        do {
            return try await lanes.withTurn(for: window.pid, until: deadline) { turn in
                try await turn.call(until: deadline) { [self] in
                    try find(window).match.map { try follow($0, as: window, incarnation: incarnation) }
                }
            }
        } catch {
            // `watch` tells its caller: closed when the window is gone, else unavailable.
            return .notFound
        }
    }

    func processExited(_ pid: Int32) {
        state.withLock { state in
            for window in Array(state.entries.keys) where window.pid == pid { close(window, in: &state) }
            state.identities = state.identities.filter { $0.key.pid != pid }
        }
    }

    /// Stored before the subscription is made, so a close that arrives at once finds it.
    private func follow(_ shown: AXWindow, as window: WindowRef, incarnation: UInt64) throws {
        let element = shown.element
        let isNew = try change(window, incarnation) { entry throws(TooManyElements) in
            if let known = entry.followed.firstIndex(where: { $0.element == element }) {
                entry.followed.append(entry.followed.remove(at: known))
                return false
            }
            guard entry.followed.count < Self.maxFollowed else { throw TooManyElements() }
            entry.followed.append(Followed(element: element))
            return true
        }
        guard isNew == true else { return }
        do {
            let observation = try accessibility.observeClose(of: shown, pid: window.pid) { [weak self] in
                self?.elementDestroyed(element, followedAs: window, incarnation: incarnation)
            }
            // An app that does not report resizes is watched all the same.
            let resizeObservation = try? accessibility.observeResize(of: shown, pid: window.pid) { [weak self] in
                self?.change(window, incarnation) { $0.resizes += 1 }
            }
            change(window, incarnation) { entry in
                guard let index = entry.followed.firstIndex(where: { $0.element == element }) else { return }
                entry.followed[index].observation = observation
                entry.followed[index].resizeObservation = resizeObservation
            }
        } catch {
            change(window, incarnation) { entry in entry.followed.removeAll { $0.element == element } }
            throw error
        }
    }

    /// Nil when the window closed, even if another one has its numbers now.
    @discardableResult
    private func change<T, E>(
        _ window: WindowRef, _ incarnation: UInt64, _ body: (inout Entry) throws(E) -> T
    ) throws(E) -> T? {
        try state.withLock { state throws(E) in
            guard state.entries[window]?.incarnation == incarnation else { return nil }
            return try body(&state.entries[window]!)
        }
    }

    /// The close is believed at once only if no other followed element is left and the window is not on
    /// screen, or there is no listing. Otherwise the element may have belonged to another window, or
    /// the window server is late. A window that may be an unselected tab is looked at first, because
    /// it is not on screen either.
    private func elementDestroyed(_ element: AXElement, followedAs window: WindowRef, incarnation: UInt64) {
        reportedCloses.withLock { _ = $0.insert(window) }
        let isListed = (try? windows()) != nil
        // Removed and marked in one step, or a match in between would trust a successor.
        let needsRecheck = state.withLock { state in
            guard var entry = state.entries[window], entry.incarnation == incarnation,
                  let index = entry.followed.firstIndex(where: { $0.element == element })
            else {
                // Of an element that is not followed any more.
                if let entry = state.entries[window], entry.recheck == nil { reportedCloses.withLock { _ = $0.remove(window) } }
                return false
            }
            entry.followed.remove(at: index)
            if entry.followed.isEmpty, !isListed || !entry.info.isOnScreen,
               !(isListed && Self.mayBeTab(entry.info, among: state.entries.values.lazy.map(\.info))) {
                close(window, in: &state)
                return false
            }
            defer { state.entries[window] = entry }
            return entry.beginRecheck()
        }
        if needsRecheck { recheck(window, incarnation: incarnation) }
    }

    /// Gives a late window server time to stop listing the window, then looks for its element afresh.
    /// Every destroyed element is followed by one complete round.
    private func recheck(_ window: WindowRef, incarnation: UInt64) {
        Task.detached { [weak self, clock] in
            repeat {
                for delay in Self.watchRetryDelays {
                    guard (try? await clock.sleep(until: clock.now + delay)) != nil, let self,
                          await isStillOpen(window, incarnation: incarnation)
                    else { return }
                }
            } while await self?.watchAgain(window, incarnation: incarnation) == false
        }
    }

    private func isStillOpen(_ window: WindowRef, incarnation: UInt64) async -> Bool {
        let isTab = await isUnselectedTab(window)
        let isListed = (try? windows()) != nil
        return state.withLock { state in
            guard let entry = state.entries[window], entry.incarnation == incarnation else { return false }
            guard entry.followed.isEmpty, !isListed || !entry.info.isOnScreen && !isTab else { return true }
            close(window, in: &state)
            return false
        }
    }

    /// False when the recheck must start over.
    private func watchAgain(_ window: WindowRef, incarnation: UInt64) async -> Bool {
        let result = try? await watch(window)
        let isDone = change(window, incarnation) { entry in
            guard entry.recheck?.mustStartOver != true else {
                entry.recheck = Recheck(mustStartOver: false)
                return false
            }
            entry.recheck = nil
            reportedCloses.withLock { _ = $0.remove(window) }
            if result != .watching {
                entry.followed = []
                lost.yield(window)
            }
            return true
        }
        return isDone ?? true
    }

    private func close(_ window: WindowRef, in state: inout State) {
        state.entries[window] = nil
        closed.yield(window)
    }
}
