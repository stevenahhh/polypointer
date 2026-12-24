import ApplicationServices
import Dispatch
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
@testable import AXDriver
@testable import SystemKit

/// An event that any number of tasks can await.
final class Signal: Sendable {
    private let state = Mutex<(fired: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func fire() {
        let waiters = state.withLock { state in
            state.fired = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let fired = state.withLock { state in
                if !state.fired { state.waiters.append(continuation) }
                return state.fired
            }
            if fired { continuation.resume() }
        }
    }
}

struct TimedOut: Error {}

/// Bounds a test await even when the operation ignores cancellation: it is abandoned at the limit
/// and `TimedOut` fails the test. No test relies on this time passing.
func within<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let (results, finish) = AsyncStream.makeStream(of: Result<T, any Error>.self, bufferingPolicy: .bufferingOldest(1))
    let work = Task.detached {
        do { finish.yield(.success(try await operation())) } catch { finish.yield(.failure(error)) }
    }
    let timer = Task.detached {
        guard (try? await Task.sleep(for: .seconds(10))) != nil else { return }
        finish.yield(.failure(TimedOut()))
    }
    defer {
        timer.cancel()
        work.cancel()
    }
    for await result in results { return try result.get() }
    throw TimedOut()
}

/// Time stands still. Short sleeps, which only pace the driver or end its wait for an effect, return
/// at once while `skipsShortSleeps` is set. All others wait for `advance`.
final class FakeClock: EngineClock {
    private struct State {
        var now = Moment(sinceOrigin: .zero)
        var skipsShortSleeps = true
        var sleepers: [UInt64: (deadline: Moment, continuation: CheckedContinuation<Bool, Never>)] = [:]
        var cancelled: Set<UInt64> = []
        var nextID: UInt64 = 0
        var skipped: [Duration] = []
        var watchers: [(deadline: Moment, signal: Signal)] = []
    }

    private let state = Mutex(State())

    var now: Moment { state.withLock { $0.now } }
    var skippedSleeps: [Duration] { state.withLock { $0.skipped } }

    func holdShortSleeps() { state.withLock { $0.skipsShortSleeps = false } }

    func sleep(until deadline: Moment) async throws {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        let woke = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let (result, ready): (Bool?, [Signal]) = state.withLock { state in
                    if state.cancelled.remove(id) != nil { return (false, []) }
                    if deadline <= state.now { return (true, []) }
                    let length = deadline.sinceOrigin - state.now.sinceOrigin
                    if state.skipsShortSleeps, length < .seconds(5) {
                        state.skipped.append(length)
                        return (true, [])
                    }
                    state.sleepers[id] = (deadline, continuation)
                    defer { state.watchers.removeAll { $0.deadline == deadline } }
                    return (nil, state.watchers.filter { $0.deadline == deadline }.map(\.signal))
                }
                for signal in ready { signal.fire() }
                if let result { continuation.resume(returning: result) }
            }
        } onCancel: {
            state.withLock { state in
                let sleeper = state.sleepers.removeValue(forKey: id)
                if sleeper == nil { state.cancelled.insert(id) }
                return sleeper?.continuation
            }?.resume(returning: false)
        }
        if !woke { throw CancellationError() }
    }

    /// Returns once a timer that fires `delay` from now is pending.
    func waitForSleeper(in delay: Duration) async throws {
        let signal = Signal()
        state.withLock { state in
            let deadline = state.now + delay
            if state.sleepers.values.contains(where: { $0.deadline == deadline }) {
                signal.fire()
            } else {
                state.watchers.append((deadline, signal))
            }
        }
        try await within { await signal.wait() }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now + duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.continuation)
        }
        for continuation in due { continuation.resume(returning: true) }
    }
}

/// A call into an app that does not return until the test opens it.
final class Blocker: Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let started = Signal()

    func block() {
        started.fire()
        gate.wait()
    }

    func open() { gate.signal() }
    func entered() async throws { try await within { await self.started.wait() } }
}

struct FakeElement: Sendable {
    var attributes: AXAttributes
    var value: AXContent?
    var children: [Int32] = []
    var links: [AXLink: Int32] = [:]
}

/// One app with one leased window. Element `n` is an accessibility reference that is equal only to
/// itself; no process is ever contacted.
final class FakeApp: AccessibilityCalls, WindowLocating {
    enum Call: Hashable, Sendable { case attributes, value, children, match, observe }

    struct State: Sendable {
        var elements: [Int32: FakeElement] = [:]
        var isTrusted = true
        var hasQuit = false
        /// Answers of `match` before the usual one.
        var matches: [WindowMatch<AXWindow>] = []
        var match: WindowMatch<AXWindow> = .one(FakeApp.window(FakeApp.root))
        var before: [Call: @Sendable (inout State) -> Void] = [:]
        var beforeEach: [Call: @Sendable (inout State) -> Void] = [:]
        var blockers: [Call: Blocker] = [:]
        /// Thrown once by the next such call.
        var failures: [Call: AXCallFailure] = [:]
        var refusesObservers = false
        var handlers: [ObjectIdentifier: @Sendable () -> Void] = [:]
        var counts: [Call: Int] = [:]
        /// Reads that would reveal something about a secure text field.
        var secretReads = 0
        mutating func change(_ id: Int32, _ body: (inout FakeElement) -> Void) { body(&elements[id]!) }

        mutating func replace(_ old: Int32, with new: Int32) {
            elements[new] = elements.removeValue(forKey: old)
            for id in elements.keys { elements[id]!.children = elements[id]!.children.map { $0 == old ? new : $0 } }
        }
    }

    static let root: Int32 = 1
    static let pid: Int32 = 100
    static let leased = WindowRef(pid: pid, windowID: 7)
    static let origin = CGPoint(x: 500, y: 30)

    private let state = Mutex(State())
    let observed = Signal()

    init() {
        change { state in
            state.elements[Self.root] = FakeElement(
                attributes: AXAttributes(role: "AXWindow", label: "B", frame: CGRect(origin: Self.origin, size: CGSize(width: 400, height: 300))))
        }
    }

    static func element(_ id: Int32) -> AXElement { AXElement(AXUIElementCreateApplication(id)) }
    static func window(_ id: Int32) -> AXWindow { AXWindow(element: element(id), title: nil, frame: .zero) }

    private static func id(_ element: AXElement) -> Int32 {
        var pid: pid_t = 0
        AXUIElementGetPid(element.raw, &pid)
        return pid
    }

    @discardableResult
    func change<T: Sendable>(_ body: (inout State) -> T) -> T { state.withLock { body(&$0) } }

    func count(_ call: Call) -> Int { change { $0.counts[call] ?? 0 } }

    func add(
        _ id: Int32, _ role: String, label: String? = nil, value: AXContent? = nil, to parent: Int32 = FakeApp.root,
        _ configure: (inout FakeElement) -> Void = { _ in }
    ) {
        var element = FakeElement(
            attributes: AXAttributes(role: role, label: label, frame: CGRect(x: 510, y: 50, width: 80, height: 20)), value: value)
        configure(&element)
        change { state in
            state.elements[id] = element
            state.elements[parent]!.children.append(id)
        }
    }

    func addButton(_ id: Int32, _ label: String?, to parent: Int32 = FakeApp.root) {
        add(id, "AXButton", label: label, to: parent)
    }

    func addSecureField(_ id: Int32, _ secret: String, to parent: Int32 = FakeApp.root) {
        add(id, "AXTextField", label: "Password", value: .text(secret), to: parent) { field in
            field.attributes.subrole = "AXSecureTextField"
            field.attributes.isSecure = true
        }
    }

    /// Runs `body` before the next such call takes its answer.
    func beforeNext(_ call: Call, _ body: @escaping @Sendable (inout State) -> Void) { change { $0.before[call] = body } }

    /// The next such call blocks.
    func hang(_ call: Call) -> Blocker {
        let blocker = Blocker()
        change { $0.blockers[call] = blocker }
        return blocker
    }

    func notify() {
        let handlers = change { Array($0.handlers.values) }
        for handler in handlers { handler() }
    }

    var observers: Int { change { $0.handlers.count } }

    // MARK: AccessibilityCalls

    private func enter(_ call: Call) throws(AXCallFailure) {
        change { $0.blockers.removeValue(forKey: call) }?.block()
        let failure = change { state in
            state.counts[call, default: 0] += 1
            state.before.removeValue(forKey: call)?(&state)
            state.beforeEach[call]?(&state)
            return state.hasQuit ? .invalidElement : state.failures.removeValue(forKey: call)
        }
        if let failure { throw failure }
    }

    private func find(_ element: AXElement) throws(AXCallFailure) -> FakeElement {
        guard let found = change({ $0.elements[Self.id(element)] }) else { throw .invalidElement }
        return found
    }

    var isTrusted: Bool { change { $0.isTrusted } }

    func attributes(of element: AXElement) throws(AXCallFailure) -> AXAttributes {
        try enter(.attributes)
        return try find(element).attributes
    }

    func value(of element: AXElement) throws(AXCallFailure) -> AXContent? {
        try enter(.value)
        return try guarded(element).value
    }

    func children(of element: AXElement, limit: Int) throws(AXCallFailure) -> (elements: [AXElement], isAll: Bool) {
        try enter(.children)
        let children = try guarded(element).children
        return (children.prefix(limit).map(Self.element), children.count <= limit)
    }

    private func guarded(_ element: AXElement) throws(AXCallFailure) -> FakeElement {
        let found = try find(element)
        if found.attributes.isSecure { change { $0.secretReads += 1 } }
        return found
    }

    func element(_ link: AXLink, of element: AXElement) throws(AXCallFailure) -> AXElement? {
        try find(element).links[link].map(Self.element)
    }
    func observeChanges(pid: Int32, _ onChange: @escaping @Sendable () -> Void) throws(AXCallFailure) -> any Sendable {
        try enter(.observe)
        if change({ $0.refusesObservers }) { throw AXCallFailure(.notificationUnsupported) }
        let observation = FakeObservation(app: self)
        change { $0.handlers[ObjectIdentifier(observation)] = onChange }
        observed.fire()
        return observation
    }

    func match(_ window: WindowRef) throws -> WindowMatch<AXWindow> {
        try enter(.match)
        return change { $0.matches.isEmpty ? $0.match : $0.matches.removeFirst() }
    }
}

private final class FakeObservation: Sendable {
    private let app: FakeApp

    init(app: FakeApp) { self.app = app }

    deinit {
        let id = ObjectIdentifier(self)
        app.change { _ = $0.handlers.removeValue(forKey: id) }
    }
}

/// The driver over a fake app.
struct Harness: Sendable {
    let app = FakeApp()
    let clock = FakeClock()
    let lanes: ProcessLanes
    let driver: AccessibilityDriver

    init(limits: WindowTree.Limits = WindowTree.Limits()) {
        lanes = ProcessLanes(clock: clock)
        driver = AccessibilityDriver(calls: app, windows: app, lanes: lanes, clock: clock, limits: limits)
    }

    func observe() async throws -> WindowContent {
        try await within { [driver] in try await driver.observe(FakeApp.leased) }
    }

    /// Observes the window and returns the reference of the element with this label, role or value.
    func ref(_ name: String) async throws -> ElementRef {
        let found = try await observe().elements.filter { [$0.label, $0.role, $0.value].contains(name) }
        guard found.count == 1 else { throw Missing(name: name, count: found.count) }
        return found[0].ref
    }

    struct Missing: Error { let name: String, count: Int }

    func signals(_ ref: ElementRef) async throws -> TargetSignals {
        try await within { [driver] in try await driver.signals(for: ref, in: FakeApp.leased) }
    }
}
