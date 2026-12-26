import Dispatch
import Synchronization
@testable import SystemKit

/// A call into a process that does not return until the test opens it.
final class Blocker: Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let started = OneShot<Void>()

    func block() {
        started.settle(())
        gate.wait()
    }

    func open() { gate.signal() }

    func entered() async throws { try await within { await self.started.wait() } }
}

final class FakeWindowServer: WindowServer {
    private struct State {
        var listed: [WindowInfo]?
        var onList: [Int: @Sendable () -> Void] = [:]
        var onEachList: (@Sendable () -> Void)?
        var lists = 0
    }

    private let state: Mutex<State>

    init(_ windows: [WindowInfo]) { state = Mutex(State(listed: windows)) }

    func windows() -> [WindowInfo]? {
        let (listed, hook, each) = state.withLock { state in
            state.lists += 1
            return (state.listed, state.onList[state.lists], state.onEachList)
        }
        hook?()
        each?()
        return listed
    }

    func set(_ windows: [WindowInfo]?) { state.withLock { $0.listed = windows } }

    /// Runs `hook` during every listing, after its result was taken.
    func afterEachListing(_ hook: @escaping @Sendable () -> Void) { state.withLock { $0.onEachList = hook } }

    /// Settles during the next listing, after its result was taken.
    func nextListing() -> OneShot<Void> {
        let listed = OneShot<Void>()
        state.withLock { $0.onList[$0.lists + 1] = { listed.settle(()) } }
        return listed
    }

    /// Runs `hook` during listing number `number`, after its result was taken.
    func afterListing(_ number: Int, _ hook: @escaping @Sendable () -> Void) {
        state.withLock { $0.onList[number] = hook }
    }
}

final class FakeObservation: AXObservation {}

final class FakeAccessibility: AccessibilitySystem {
    private struct State {
        var windows: [Int32: [AXWindow]] = [:]
        /// No entry: the app does not answer. A nil entry: it answers that it has no focused window.
        var focused: [Int32: AXWindow?] = [:]
        var blockers: [Int32: Blocker] = [:]
        var focusHandlers: [Int32: @Sendable () -> Void] = [:]
        var layoutHandlers: [Int32: @Sendable () -> Void] = [:]
        var closeObservations: [CloseObservation] = []
        var resizeObservations: [CloseObservation] = []
        var refusesResizeObservers = false
        var onFocusRead: (@Sendable () -> Void)?
        var reads = 0
        var closesOnObserve = false
        var refusesObservers = false
        var onEachCall: (@Sendable () -> Void)?
        var putAway = false
        var tabs: [AXElement: [AXTab]] = [:]
        var closeWaiters: [AXWindow: OneShot<Void>] = [:]
        /// What an element of a window that was named once answers, whichever Space is shown.
        var answering: [AXElement: AXWindow] = [:]
    }

    private struct CloseObservation {
        let window: AXWindow
        let handler: @Sendable () -> Void
        weak var observation: FakeObservation?
    }

    private let state = Mutex(State())

    var focusReads: Int { state.withLock { $0.reads } }
    var liveCloseObservations: Int { state.withLock { $0.closeObservations.count { $0.observation != nil } } }

    func setWindows(_ windows: [AXWindow], pid: Int32) {
        state.withLock { state in
            state.windows[pid] = windows
            for window in windows { state.answering[window.element] = window }
        }
    }

    /// Another Space is shown: the app names no window, and the elements it named go on answering.
    func showOtherSpace(pid: Int32) { state.withLock { $0.windows[pid] = [] } }
    /// The app destroyed the element, or it answers nothing any more.
    func destroy(_ window: AXWindow) { state.withLock { _ = $0.answering.removeValue(forKey: window.element) } }
    func window(of element: AXElement, pid: Int32) throws -> AXWindow {
        guard let window = state.withLock({ $0.answering[element] }) else { throw AXFailure(code: -1) }
        return window
    }
    func setFocused(_ window: AXWindow, pid: Int32) { state.withLock { $0.focused[pid] = window } }
    func setNoFocusedWindow(pid: Int32) { state.withLock { $0.focused[pid] = .some(nil) } }
    func stopAnswering(pid: Int32) { state.withLock { $0.windows[pid] = nil } }
    func stopAnsweringFocus(pid: Int32) { state.withLock { $0.focused[pid] = nil } }

    /// The next call into `pid` blocks.
    func hang(_ pid: Int32) -> Blocker {
        let blocker = Blocker()
        state.withLock { $0.blockers[pid] = blocker }
        return blocker
    }

    /// Runs once, after the next focus read took its answer and before it returns.
    func duringNextFocusRead(_ hook: @escaping @Sendable () -> Void) { state.withLock { $0.onFocusRead = hook } }

    /// Every window is minimized.
    func putAway() { state.withLock { $0.putAway = true } }
    func isPutAway(_ window: AXWindow, pid: Int32) -> Bool { state.withLock { $0.putAway } }

    func setTabs(_ tabs: [AXTab], of window: AXWindow) { state.withLock { $0.tabs[window.element] = tabs } }
    func tabBars(of window: AXWindow) throws -> [[AXTab]] { state.withLock { $0.tabs[window.element] }.map { [$0] } ?? [] }

    /// Settles when the close of `window` is observed next.
    func nextCloseObservation(of window: AXWindow) -> OneShot<Void> {
        let observed = OneShot<Void>()
        state.withLock { $0.closeWaiters[window] = observed }
        return observed
    }

    func refuseResizeObservers() { state.withLock { $0.refusesResizeObservers = true } }
    func refuseObservers() { state.withLock { $0.refusesObservers = true } }

    /// Runs `hook` during every read and close subscription, after its result was taken.
    func afterEachCall(_ hook: @escaping @Sendable () -> Void) { state.withLock { $0.onEachCall = hook } }

    /// Every window is destroyed the moment its close is observed.
    func closeOnObserve() { state.withLock { $0.closesOnObserve = true } }

    func notifyFocus(_ pid: Int32) { state.withLock { $0.focusHandlers[pid] }?() }
    func notifyLayout(_ pid: Int32) { state.withLock { $0.layoutHandlers[pid] }?() }
    /// Only a subscription that is still held hears of the close. The element answers nothing after it.
    func notifyClose(_ window: AXWindow) {
        destroy(window)
        let live = state.withLock { $0.closeObservations.filter { $0.window == window && $0.observation != nil } }
        for observer in live { observer.handler() }
    }

    private func enter(_ pid: Int32) { state.withLock { $0.blockers.removeValue(forKey: pid) }?.block() }

    func windows(pid: Int32) throws -> [AXWindow] {
        enter(pid)
        let (windows, each) = state.withLock { ($0.windows[pid], $0.onEachCall) }
        each?()
        guard let windows else { throw AXFailure(code: -1) }
        return windows
    }

    func focusedWindow(pid: Int32) throws -> AXWindow? {
        enter(pid)
        let (window, hook, each) = state.withLock { state in
            state.reads += 1
            defer { state.onFocusRead = nil }
            return (state.focused[pid], state.onFocusRead, state.onEachCall)
        }
        hook?()
        each?()
        guard let window else { throw AXFailure(code: -1) }
        return window
    }

    func observeFocus(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation {
        state.withLock { $0.focusHandlers[pid] = onChange }
        return FakeObservation()
    }

    func observeLayout(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws -> any AXObservation {
        state.withLock { $0.layoutHandlers[pid] = onChange }
        return FakeObservation()
    }

    func notifyResize(_ window: AXWindow) {
        let live = state.withLock { $0.resizeObservations.filter { $0.window == window && $0.observation != nil } }
        for observer in live { observer.handler() }
    }

    func observeResize(of window: AXWindow, pid: Int32, _ onResize: @escaping @Sendable () -> Void) throws -> any AXObservation {
        if state.withLock({ $0.refusesResizeObservers }) { throw AXFailure(code: -1) }
        let observation = FakeObservation()
        state.withLock { $0.resizeObservations.append(CloseObservation(window: window, handler: onResize, observation: observation)) }
        return observation
    }

    func observeClose(of window: AXWindow, pid: Int32, _ onClose: @escaping @Sendable () -> Void) throws -> any AXObservation {
        if state.withLock({ $0.refusesObservers }) { throw AXFailure(code: -1) }
        let observation = FakeObservation()
        state.withLock { state in
            state.closeObservations.append(CloseObservation(window: window, handler: onClose, observation: observation))
        }
        if state.withLock({ $0.closesOnObserve }) { onClose() }
        state.withLock { $0.closeWaiters.removeValue(forKey: window) }?.settle(())
        state.withLock { $0.onEachCall }?()
        return observation
    }
}
