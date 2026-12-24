import CoreGraphics
import SeatCore
import Synchronization

public struct WindowInfo: Hashable, Sendable {
    public let window: WindowRef
    /// In global points, origin at the top left of the main display.
    public let frame: CGRect
    /// Nil when the window has no title or Screen Recording is not granted.
    public let title: String?
    /// 0 for ordinary windows; panels, menus and the Dock use others.
    public let layer: Int
    public let isOnScreen: Bool
    public let appName: String?
    public let bundleIdentifier: String?
    /// When the owning process started; tells a reused process identifier from the original. Nil when
    /// the system did not say, which is no evidence of a different process.
    public let processStart: ProcessStart?

    init(
        window: WindowRef, frame: CGRect, title: String? = nil, layer: Int = 0, isOnScreen: Bool = true,
        appName: String? = nil, bundleIdentifier: String? = nil, processStart: ProcessStart? = nil
    ) {
        self.window = window
        self.frame = frame
        self.title = title
        self.layer = layer
        self.isOnScreen = isOnScreen
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.processStart = processStart
    }
}

/// The start time of a process since 1970. Two processes that used the same identifier one after the
/// other differ in it.
public struct ProcessStart: Hashable, Sendable {
    public let seconds: UInt64
    public let microseconds: UInt64
}

/// Lists every window of the login session, or nil when the window server gives no answer.
protocol WindowServer: Sendable {
    func windows() -> [WindowInfo]?
}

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
    }

    private struct Recheck {
        /// There was a new reason since the current round began, which that round may have missed.
        let mustStartOver: Bool
    }

    private struct State {
        var entries: [WindowRef: Entry] = [:]
        var nextIncarnation: UInt64 = 0
    }

    private struct TooManyElements: Error {}

    private static let watchTimeout = Duration.seconds(2)
    /// An ordinary window needs one or two. An app that keeps replacing the element of a window ends
    /// the watch with `lostWatches` instead of dropping an element that may be the right one.
    static let maxFollowed = 4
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
    private let accessibility: any AccessibilitySystem
    private let lanes: ProcessLanes
    private let clock: any EngineClock
    private let state = Mutex(State())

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
            let present = Set(listed.map(\.window))
            for window in Array(state.entries.keys) where !present.contains(window) { close(window, in: &state) }
            for info in listed {
                let known = state.entries[info.window]?.processStart
                if let known, let now = info.processStart, known != now { close(info.window, in: &state) }
                if state.entries[info.window] == nil {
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

    /// Finds the accessibility window that shows `window`. It blocks on calls into the process, so
    /// run it inside a turn on the lane of that process. Throws when the app or the window server
    /// gives no answer. A match counts only if the app says the same before and after the listing,
    /// and a window that is not on screen matches only one that is minimized or whose app is hidden.
    /// For a watched window the answer is `changed` while it is rechecked whether it closed.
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
        return isTrusted(one, as: window, among: shown) ? found : .changed
    }

    private func find(_ window: WindowRef) throws -> (match: WindowMatch<AXWindow>, shown: [AXWindow]) {
        let before = try accessibility.windows(pid: window.pid)
        let listed = try windows()
        let found = WindowMatching.accessibilityWindow(for: window, among: before, in: listed)
        if case .one(let shown) = found, !Self.isOnScreen(window, in: listed),
           !accessibility.isPutAway(shown, pid: window.pid) {
            return (.changed, before)
        }
        let after = try accessibility.windows(pid: window.pid)
        guard found == WindowMatching.accessibilityWindow(for: window, among: after, in: listed) else {
            return (.changed, after)
        }
        if case .one = found { return (found, after) }
        return (before == after ? found : .changed, after)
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

    private static func isOnScreen(_ window: WindowRef, in listed: [WindowInfo]) -> Bool {
        listed.contains { $0.window == window && $0.isOnScreen }
    }

    /// Where the human is while `pid` is in front, by the same rule as `match` and blocking like it.
    /// Nil when the answers do not settle it. `shown` is what the app answered last.
    func focus(of pid: Int32) throws -> (focus: HumanFocus?, shown: [AXWindow]) {
        let before = try read(pid)
        let listed = try windows()
        let after = try read(pid)
        let focus = Self.focus(before, pid: pid, in: listed)
        let isStable = before.focused == after.focused && focus == Self.focus(after, pid: pid, in: listed)
        return (isStable ? focus : nil, after.all)
    }

    private func read(_ pid: Int32) throws -> AXWindows {
        AXWindows(focused: try accessibility.focusedWindow(pid: pid), all: try accessibility.windows(pid: pid))
    }

    private static func focus(_ shown: AXWindows, pid: Int32, in listed: [WindowInfo]) -> HumanFocus? {
        guard let focused = shown.focused else {
            // Some apps name no window although one is key, so an app with a window on screen is unknown.
            let hasWindow = listed.contains { $0.window.pid == pid && $0.isOnScreen }
            return hasWindow ? nil : .noKeyWindow(frontApp: pid)
        }
        let match = WindowMatching.window(for: focused, among: shown.all, pid: pid, in: listed)
        guard case .one(let window) = match, isOnScreen(window, in: listed) else { return nil }
        return .window(window)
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
        return state.withLock { state in
            guard state.entries[window]?.incarnation == incarnation else { return .closed }
            switch found {
            case .one: return .watching
            case .ambiguous: return .ambiguous
            case .notFound, .changed: return .unavailable
            }
        }
    }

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
        }
    }

    /// Stored before the subscription is made, so a close that arrives at once finds it.
    private func follow(_ shown: AXWindow, as window: WindowRef, incarnation: UInt64) throws {
        let element = shown.element
        let count = change(window, incarnation) { entry in
            let known = entry.followed.firstIndex { $0.element == element }.map { entry.followed.remove(at: $0) }
            guard known != nil || entry.followed.count < Self.maxFollowed else { return Self.maxFollowed + 1 }
            entry.followed.append(known ?? Followed(element: element))
            return known == nil ? entry.followed.count : 0
        }
        guard let count, count > 0 else { return }
        guard count <= Self.maxFollowed else { throw TooManyElements() }
        do {
            let observation = try accessibility.observeClose(of: shown, pid: window.pid) { [weak self] in
                self?.elementDestroyed(element, followedAs: window, incarnation: incarnation)
            }
            change(window, incarnation) { entry in
                guard let index = entry.followed.firstIndex(where: { $0.element == element }) else { return }
                entry.followed[index].observation = observation
            }
        } catch {
            change(window, incarnation) { entry in entry.followed.removeAll { $0.element == element } }
            throw error
        }
    }

    /// Nil when the window closed, even if another one has its numbers now.
    @discardableResult
    private func change<T>(_ window: WindowRef, _ incarnation: UInt64, _ body: (inout Entry) -> T) -> T? {
        state.withLock { state in
            guard state.entries[window]?.incarnation == incarnation else { return nil }
            return body(&state.entries[window]!)
        }
    }

    /// The close is believed at once only if no other followed element is left and the window is not on
    /// screen, or there is no listing. Otherwise the element may have belonged to another window, or
    /// the window server is late.
    private func elementDestroyed(_ element: AXElement, followedAs window: WindowRef, incarnation: UInt64) {
        let isListed = (try? windows()) != nil
        // Removed and marked in one step, or a match in between would trust a successor.
        let needsRecheck = state.withLock { state in
            guard var entry = state.entries[window], entry.incarnation == incarnation,
                  let index = entry.followed.firstIndex(where: { $0.element == element })
            else { return false }
            entry.followed.remove(at: index)
            if entry.followed.isEmpty, !isListed || !entry.info.isOnScreen {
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
                          isStillOpen(window, incarnation: incarnation)
                    else { return }
                }
            } while await self?.watchAgain(window, incarnation: incarnation) == false
        }
    }

    private func isStillOpen(_ window: WindowRef, incarnation: UInt64) -> Bool {
        let isListed = (try? windows()) != nil
        return state.withLock { state in
            guard let entry = state.entries[window], entry.incarnation == incarnation else { return false }
            guard entry.followed.isEmpty, !isListed || !entry.info.isOnScreen else { return true }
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
