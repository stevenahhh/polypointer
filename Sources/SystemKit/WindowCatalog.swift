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
    /// `closedWindows` reports the close when it happens.
    case watching
    case closed
    /// The window cannot be told apart from another one of its process.
    case ambiguous
    /// Accessibility did not answer or does not show the window. The close is reported only by a
    /// later `windows()` call or when the process exits.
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
        var watch: (any AXObservation)?
    }

    private struct State {
        var entries: [WindowRef: Entry] = [:]
        var nextIncarnation: UInt64 = 0
    }

    private static let watchTimeout = Duration.seconds(2)

    /// Every closed window once, for `SeatEngine.windowClosed`. It supports one consumer.
    public let closedWindows: AsyncStream<WindowRef>
    private let closed: AsyncStream<WindowRef>.Continuation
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

    /// Finds the window that an accessibility window of `pid` shows, in a fresh listing.
    public func match(_ window: AXWindow, pid: Int32) throws(WindowCatalogError) -> WindowMatch<WindowRef> {
        WindowMatching.window(for: window, pid: pid, in: try windows())
    }

    /// Finds the accessibility window that shows `window`, in a fresh listing. `candidates` must
    /// be all accessibility windows of its process.
    public func match(_ window: WindowRef, among candidates: [AXWindow]) throws(WindowCatalogError) -> WindowMatch<AXWindow> {
        WindowMatching.accessibilityWindow(for: window, among: candidates, in: try windows())
    }

    /// Reports the close of `window` as it happens. Call it after leasing: a window that closed
    /// before or during the call returns `closed`, so no close falls between the two.
    public func watch(_ window: WindowRef) async throws(WindowCatalogError) -> WindowWatch {
        try windows()
        guard let incarnation = state.withLock({ $0.entries[window]?.incarnation }) else { return .closed }
        let found = await subscribe(to: window, incarnation: incarnation)
        try windows()
        return state.withLock { state in
            guard state.entries[window]?.incarnation == incarnation else { return .closed }
            switch found {
            case .one(let observation):
                state.entries[window]?.watch = observation
                return .watching
            case .ambiguous: return .ambiguous
            case .notFound: return .unavailable
            }
        }
    }

    private func subscribe(to window: WindowRef, incarnation: UInt64) async -> WindowMatch<any AXObservation> {
        let deadline = clock.now + Self.watchTimeout
        do {
            return try await lanes.withTurn(for: window.pid, until: deadline) { turn in
                try await turn.call(until: deadline) { [self] () -> WindowMatch<any AXObservation> in
                    switch try match(window, among: accessibility.windows(pid: window.pid)) {
                    case .notFound: return .notFound
                    case .ambiguous: return .ambiguous
                    case .one(let shown):
                        return .one(try accessibility.observeClose(of: shown, pid: window.pid) { [weak self] in
                            self?.windowDestroyed(window, incarnation: incarnation)
                        })
                    }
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

    private func windowDestroyed(_ window: WindowRef, incarnation: UInt64) {
        state.withLock { state in
            if state.entries[window]?.incarnation == incarnation { close(window, in: &state) }
        }
    }

    private func close(_ window: WindowRef, in state: inout State) {
        state.entries[window] = nil
        closed.yield(window)
    }
}
