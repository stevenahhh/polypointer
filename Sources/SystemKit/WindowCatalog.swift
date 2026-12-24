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
    /// When the owning process started; tells a reused process identifier from the original.
    let processStart: ProcessStart?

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

struct ProcessStart: Hashable, Sendable {
    let seconds: UInt64
    let microseconds: UInt64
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
        /// Distinguishes two windows that used the same `WindowRef` one after the other.
        let incarnation: UInt64
        var watch: Watch?
    }

    private struct Watch: Sendable {
        let element: AXElement
        let observation: any AXObservation
    }

    private struct State {
        var entries: [WindowRef: Entry] = [:]
        var nextIncarnation: UInt64 = 0
    }

    private static let watchTimeout = Duration.seconds(2)
    /// How long `watch` waits before it asks again when a window changed during the comparison.
    static let watchRetryDelays: [Duration] = [.milliseconds(100), .milliseconds(500)]

    /// Every closed window once, for `SeatEngine.windowClosed`. It supports one consumer.
    public let closedWindows: AsyncStream<WindowRef>
    private let closed: AsyncStream<WindowRef>.Continuation
    /// Windows whose watch turned out to follow another window and could not be corrected. They are
    /// still open; from here on their close is reported as after `WindowWatch.unavailable`. It
    /// supports one consumer.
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
                if let known = state.entries[info.window]?.info.processStart, let now = info.processStart, known != now {
                    close(info.window, in: &state)
                }
                if state.entries[info.window] == nil {
                    state.nextIncarnation += 1
                    state.entries[info.window] = Entry(info: info, incarnation: state.nextIncarnation)
                } else {
                    state.entries[info.window]?.info = info
                }
            }
            return listed
        }
    }

    /// Finds the accessibility window that shows `window`. It blocks on calls into the process, so
    /// run it inside a turn on the lane of that process. Throws when the app or the window server
    /// gives no answer. A match counts only if the app says the same before and after the listing,
    /// and a window that is not on screen matches only one that is minimized or whose app is hidden.
    ///
    /// What stays open: the app still reports the old frame of a window that moved away, and does not
    /// show `window`, which is on screen at that frame. Then the element belongs to the other window.
    /// So read the frame of the element again after acting, and treat a difference as uncertain.
    public func match(_ window: WindowRef) throws -> WindowMatch<AXWindow> {
        let before = try accessibility.windows(pid: window.pid)
        let listed = try windows()
        let found = WindowMatching.accessibilityWindow(for: window, among: before, in: listed)
        if case .one(let shown) = found, !Self.isOnScreen(window, in: listed),
           !accessibility.isPutAway(shown, pid: window.pid) {
            return .changed
        }
        let after = try accessibility.windows(pid: window.pid)
        guard found == WindowMatching.accessibilityWindow(for: window, among: after, in: listed) else { return .changed }
        guard case .one(let shown) = found else { return before == after ? found : .changed }
        correctWatch(of: window, shownBy: shown)
        return found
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
            case .one(let watch):
                state.entries[window]?.watch = watch
                return .watching
            case .ambiguous: return .ambiguous
            case .notFound, .changed: return .unavailable
            }
        }
    }

    private func subscribe(
        to window: WindowRef, incarnation: UInt64, until deadline: Moment
    ) async -> WindowMatch<Watch> {
        do {
            return try await lanes.withTurn(for: window.pid, until: deadline) { turn in
                try await turn.call(until: deadline) { [self] in
                    try match(window).map { try follow($0, as: window, incarnation: incarnation) }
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

    private func follow(_ shown: AXWindow, as window: WindowRef, incarnation: UInt64) throws -> Watch {
        let element = shown.element
        return Watch(element: element, observation: try accessibility.observeClose(of: shown, pid: window.pid) { [weak self] in
            self?.elementDestroyed(element, watchedAs: window, incarnation: incarnation)
        })
    }

    /// A later match can show that the watch follows another window.
    private func correctWatch(of window: WindowRef, shownBy shown: AXWindow) {
        let wrong = state.withLock { state -> UInt64? in
            guard let entry = state.entries[window], let watch = entry.watch, watch.element != shown.element else { return nil }
            return entry.incarnation
        }
        guard let incarnation = wrong else { return }
        let watch = try? follow(shown, as: window, incarnation: incarnation)
        state.withLock { state in
            guard state.entries[window]?.incarnation == incarnation else { return }
            state.entries[window]?.watch = watch
            if watch == nil { lost.yield(window) }
        }
    }

    /// A window that is still on screen did not close: the window server is late, or the watch
    /// followed another window.
    private func elementDestroyed(_ element: AXElement, watchedAs window: WindowRef, incarnation: UInt64) {
        guard !isSettled(window, incarnation: incarnation, afterCloseOf: element) else { return }
        Task.detached { [weak self, clock] in
            for delay in Self.watchRetryDelays {
                guard (try? await clock.sleep(until: clock.now + delay)) != nil, let self else { return }
                if isSettled(window, incarnation: incarnation, afterCloseOf: element) { return }
            }
            await self?.watchAgain(window, incarnation: incarnation)
        }
    }

    /// Reports the window closed, unless it is still on screen: then the answer is false. Without a
    /// listing the notification is believed. A watch that follows another element by now is right.
    private func isSettled(_ window: WindowRef, incarnation: UInt64, afterCloseOf element: AXElement) -> Bool {
        let listed = try? windows()
        return state.withLock { state in
            guard let entry = state.entries[window], entry.incarnation == incarnation else { return true }
            if let watch = entry.watch, watch.element != element { return true }
            if listed != nil, entry.info.isOnScreen { return false }
            close(window, in: &state)
            return true
        }
    }

    private func watchAgain(_ window: WindowRef, incarnation: UInt64) async {
        let isOpen = state.withLock { state in
            guard state.entries[window]?.incarnation == incarnation else { return false }
            state.entries[window]?.watch = nil
            return true
        }
        guard isOpen else { return }
        switch try? await watch(window) {
        case .watching, .closed: break
        case .ambiguous, .unavailable, nil: lost.yield(window)
        }
    }

    private func close(_ window: WindowRef, in state: inout State) {
        state.entries[window] = nil
        closed.yield(window)
    }
}
