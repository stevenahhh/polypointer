import ApplicationServices
import Dispatch
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import Testing
@testable import SystemKit

final class FakeClock: EngineClock {
    private struct State {
        var now = Moment(sinceOrigin: .zero)
        var sleepers: [UInt64: (deadline: Moment, outcome: OneShot<Bool>)] = [:]
        var cancelled: Set<UInt64> = []
        var nextID: UInt64 = 0
        var watchers: [(holds: @Sendable ([Moment]) -> Bool, ready: OneShot<Void>)] = []
    }

    private let state = Mutex(State())

    var now: Moment { state.withLock { $0.now } }
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func sleep(until deadline: Moment) async throws {
        let outcome = OneShot<Bool>()
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        let woke = await withTaskCancellationHandler {
            let ready: [OneShot<Void>] = state.withLock { state in
                if state.cancelled.remove(id) != nil {
                    outcome.settle(false)
                } else if deadline <= state.now {
                    outcome.settle(true)
                } else {
                    state.sleepers[id] = (deadline, outcome)
                    let deadlines = state.sleepers.values.map(\.deadline)
                    defer { state.watchers.removeAll { $0.holds(deadlines) } }
                    return state.watchers.filter { $0.holds(deadlines) }.map(\.ready)
                }
                return []
            }
            for watcher in ready { watcher.settle(()) }
            return await outcome.wait()
        } onCancel: {
            state.withLock { state in
                let sleeper = state.sleepers.removeValue(forKey: id)
                if sleeper == nil { state.cancelled.insert(id) }
                return sleeper?.outcome
            }?.settle(false)
        }
        if !woke { throw CancellationError() }
    }

    /// Returns once at least `count` timers are pending.
    func waitForSleepers(_ count: Int) async throws {
        try await wait { $0.count >= count }
    }

    /// Returns once a timer that fires `delay` from now is pending.
    func waitForSleeper(in delay: Duration) async throws {
        let deadline = now + delay
        try await wait { $0.contains(deadline) }
    }

    private func wait(until holds: @escaping @Sendable ([Moment]) -> Bool) async throws {
        let ready = OneShot<Void>()
        state.withLock { state in
            if holds(state.sleepers.values.map(\.deadline)) { ready.settle(()) } else { state.watchers.append((holds, ready)) }
        }
        try await within { await ready.wait() }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now + duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.outcome)
        }
        for outcome in due { outcome.settle(true) }
    }
}

struct TimedOut: Error {}

/// Bounds a test await even when the operation ignores cancellation: the operation is abandoned
/// at the limit and `TimedOut` fails the test. No test relies on this time passing.
func within<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let outcome = OneShot<Result<T, any Error>>()
    let work = Task {
        do { outcome.settle(.success(try await operation())) } catch { outcome.settle(.failure(error)) }
    }
    let timer = Task {
        guard (try? await Task.sleep(for: .seconds(10))) != nil else { return }
        outcome.settle(.failure(TimedOut()))
    }
    let result = await outcome.wait()
    timer.cancel()
    if case .failure(let error) = result, error is TimedOut { work.cancel() }
    return try result.get()
}

func value<T: Sendable>(_ task: Task<T, any Error>) async throws -> T { try await within { try await task.value } }

func laneError<T: Sendable>(_ task: Task<T, any Error>) async throws -> LaneError? {
    do {
        _ = try await value(task)
        return nil
    } catch let error as LaneError {
        return error
    }
}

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
        var onFocusRead: (@Sendable () -> Void)?
        var reads = 0
        var closesOnObserve = false
        var refusesObservers = false
        var onEachCall: (@Sendable () -> Void)?
        var putAway = false
        var closeWaiters: [AXWindow: OneShot<Void>] = [:]
    }

    private struct CloseObservation {
        let window: AXWindow
        let handler: @Sendable () -> Void
        weak var observation: FakeObservation?
    }

    private let state = Mutex(State())

    var focusReads: Int { state.withLock { $0.reads } }
    var liveCloseObservations: Int { state.withLock { $0.closeObservations.count { $0.observation != nil } } }

    func setWindows(_ windows: [AXWindow], pid: Int32) { state.withLock { $0.windows[pid] = windows } }
    func setFocused(_ window: AXWindow, pid: Int32) { state.withLock { $0.focused[pid] = window } }
    func setNoFocusedWindow(pid: Int32) { state.withLock { $0.focused[pid] = .some(nil) } }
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

    /// Settles when the close of `window` is observed next.
    func nextCloseObservation(of window: AXWindow) -> OneShot<Void> {
        let observed = OneShot<Void>()
        state.withLock { $0.closeWaiters[window] = observed }
        return observed
    }

    func refuseObservers() { state.withLock { $0.refusesObservers = true } }

    /// Runs `hook` during every read and close subscription, after its result was taken.
    func afterEachCall(_ hook: @escaping @Sendable () -> Void) { state.withLock { $0.onEachCall = hook } }

    /// Every window is destroyed the moment its close is observed.
    func closeOnObserve() { state.withLock { $0.closesOnObserve = true } }

    func notifyFocus(_ pid: Int32) { state.withLock { $0.focusHandlers[pid] }?() }
    func notifyLayout(_ pid: Int32) { state.withLock { $0.layoutHandlers[pid] }?() }
    /// Only a subscription that is still held hears of the close.
    func notifyClose(_ window: AXWindow) {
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

enum Fixture {
    static let editor: Int32 = 100
    static let browser: Int32 = 200
    static let a = WindowRef(pid: editor, windowID: 1)
    static let b = WindowRef(pid: editor, windowID: 2)
    static let page = WindowRef(pid: browser, windowID: 3)
    static let frameA = CGRect(x: 0, y: 30, width: 400, height: 300)
    static let frameB = CGRect(x: 500, y: 30, width: 400, height: 300)
    static let framePage = CGRect(x: 100, y: 100, width: 800, height: 600)

    static let infoA = info(a, frameA, "A")
    static let infoB = info(b, frameB, "B")
    static let infoPage = info(page, framePage, "Page")
    /// Distinct pids give distinct element references; no process is contacted.
    static let shownA = shown(1, frameA, "A")
    static let shownB = shown(2, frameB, "B")
    static let shownPage = shown(3, framePage, "Page")

    static func info(
        _ window: WindowRef, _ frame: CGRect, _ title: String?, start: UInt64? = 1, onScreen: Bool = true
    ) -> WindowInfo {
        WindowInfo(
            window: window, frame: frame, title: title, isOnScreen: onScreen,
            processStart: start.map { ProcessStart(seconds: $0, microseconds: 0) })
    }

    static func shown(_ element: Int32, _ frame: CGRect, _ title: String?) -> AXWindow {
        AXWindow(element: AXElement(AXUIElementCreateApplication(element)), title: title, frame: frame)
    }
}

/// The wired services over fakes: the editor with windows A and B, the browser with one page.
struct Harness: Sendable {
    let clock = FakeClock()
    let server = FakeWindowServer([Fixture.infoA, Fixture.infoB, Fixture.infoPage])
    let accessibility = FakeAccessibility()
    let services: SystemServices

    init() {
        services = SystemServices(clock: clock, server: server, accessibility: accessibility)
        accessibility.setWindows([Fixture.shownA, Fixture.shownB], pid: Fixture.editor)
        accessibility.setWindows([Fixture.shownPage], pid: Fixture.browser)
        accessibility.setFocused(Fixture.shownA, pid: Fixture.editor)
        accessibility.setFocused(Fixture.shownPage, pid: Fixture.browser)
    }

    var catalog: WindowCatalog { services.catalog }
    var focus: HumanFocusMonitor { services.focus }
    var lanes: ProcessLanes { services.lanes }

    func watch(_ window: WindowRef) async throws -> WindowWatch {
        try await within { try await catalog.watch(window) }
    }

    func activate(_ pid: Int32) async throws {
        focus.appActivated(pid)
        try await settle()
    }

    func settle() async throws { try await within { await focus.settled() } }

    /// Lets the pending retry of the focus monitor run and waits for its end.
    func retry(after delay: Duration = .milliseconds(100)) async throws {
        try await clock.waitForSleeper(in: delay)
        clock.advance(by: delay)
        try await settle()
    }

    /// Both windows of the editor at the frame of A, so only a title could tell them apart.
    func stack(title: String?) {
        server.set([Fixture.info(Fixture.a, Fixture.frameA, title), Fixture.info(Fixture.b, Fixture.frameA, title)])
        accessibility.setFocused(Fixture.shown(1, Fixture.frameA, title), pid: Fixture.editor)
        accessibility.setWindows(
            [Fixture.shown(1, Fixture.frameA, title), Fixture.shown(2, Fixture.frameA, title)], pid: Fixture.editor)
    }

    /// The window server moves A away. The app reports it only after `appReportsMoveOfA`.
    func serverMovesA(title: String?, bOnScreen: Bool = true) {
        server.set([
            Fixture.info(Fixture.a, Fixture.frameB, title),
            Fixture.info(Fixture.b, Fixture.frameA, title, onScreen: bOnScreen),
        ])
    }

    func appReportsMoveOfA(title: String?) {
        accessibility.setFocused(Fixture.shown(1, Fixture.frameB, title), pid: Fixture.editor)
        accessibility.setWindows(
            [Fixture.shown(1, Fixture.frameB, title), Fixture.shown(2, Fixture.frameA, title)], pid: Fixture.editor)
    }

    func next(of stream: AsyncStream<WindowRef>) async throws -> WindowRef? {
        try await within { await stream.first { _ in true } }
    }

    /// Every close reported so far, in order.
    func closes() async throws -> [WindowRef] {
        let sentinel = WindowRef(pid: 999, windowID: 999)
        server.set([Fixture.info(sentinel, .zero, nil)])
        try catalog.windows()
        services.processExited(sentinel.pid)
        return try await within {
            var closed: [WindowRef] = []
            for await window in catalog.closedWindows {
                if window == sentinel { break }
                closed.append(window)
            }
            return closed
        }
    }
}
