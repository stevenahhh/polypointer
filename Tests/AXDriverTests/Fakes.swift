import ApplicationServices
import Dispatch
@_spi(PermitMint) import SeatCore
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

final class FakeFocus: HumanFocusSource {
    private let log: Mutex<HumanFocusLog>

    init(_ focus: HumanFocus) { log = Mutex(HumanFocusLog(focus)) }

    func move(to focus: HumanFocus) { log.withLock { $0.record(focus) } }
    func trail(since mark: HumanFocusMark?) -> HumanFocusTrail { log.withLock { $0.trail(since: mark) } }
}

/// Stands in for the engine: counts authorized events and refuses from a chosen one on.
final class FakeValidity: PermitValidity {
    private struct State {
        var epoch: UInt64 = 1
        var events = 0
        var refusal: (from: Int, error: ActionError)?
        var onAuthorize: [Int: @Sendable () -> Void] = [:]
    }

    private let state = Mutex(State())
    let stopSignal = StopSignal()
    var currentEpoch: UInt64 { state.withLock { $0.epoch } }

    func returnUnusedEvent() { state.withLock { $0.events = max(0, $0.events - 1) } }

    /// A stop, quit, sleep or lock, while the engine is stuck and releases nothing.
    func stop() { state.withLock { $0.epoch += 1 } }

    var events: Int { state.withLock { $0.events } }

    func refuse(from event: Int, with error: ActionError) { state.withLock { $0.refusal = (event, error) } }
    /// Runs `hook` while event number `event` is being authorized.
    func during(_ event: Int, _ hook: @escaping @Sendable () -> Void) { state.withLock { $0.onAuthorize[event] = hook } }

    func authorizeEvent(deadline: Moment, unless refusal: ActionError?) throws(ActionError) {
        state.withLock { $0.onAuthorize[$0.events + 1] }?()
        try state.withLock { state throws(ActionError) in
            if let refusal = state.refusal, state.events + 1 >= refusal.from { throw refusal.error }
            if let refusal { throw refusal }
            state.events += 1
        }
    }
}

struct FakeElement: Sendable {
    var attributes: AXAttributes
    /// What the app answers for these attributes instead of what it has: an error number, as in the multiple read.
    var answers: [String: AXError] = [:]
    /// What the app answers with a text for these attributes, such as a placeholder.
    var texts: [String: String] = [:]
    var value: AXContent?
    var selection: NSRange?
    var children: [Int32] = []
    var canPress = false
    var settable: Set<AXSettable> = []
    var links: [AXLink: Int32] = [:]
}

/// One app with one leased window. Element `n` is an accessibility reference that is equal only to
/// itself; no process is ever contacted.
final class FakeApp: AccessibilityCalls, WindowLocating {
    enum Call: Hashable, Sendable { case attributes, value, children, press, set, focusedWindow, mainWindow, windows, match, observe, canPress, canSet, selectedRows }

    struct State: Sendable {
        var elements: [Int32: FakeElement] = [:]
        /// The key and the main window, as the app names them also while it is not in front.
        var focused: Int32? = FakeApp.root
        var main: Int32? = FakeApp.root
        var windows = [FakeApp.root, FakeApp.humanWindow]
        var modal: Set<Int32> = []
        var focusedElement: Int32?
        /// The element at every point, and the last point asked for.
        var hit: Int32?
        var askedPoint: CGPoint?
        var isFrontmost = false
        var isTrusted = true
        var hasQuit = false
        /// Answers of `match` before the usual one.
        var matches: [WindowMatch<AXWindow>] = []
        var match: WindowMatch<AXWindow> = .one(FakeApp.window(FakeApp.root))
        /// Whether the leased window exists, and whether it is a tab that is not selected.
        var isListed = true
        var isWaitingToBeShown = false
        var isUnselectedTab = false
        var onPress: @Sendable (Int32, inout State) -> Void = { _, _ in }
        /// Replaces what a set does.
        var onSet: (@Sendable (Int32, AXSettable, AXContent, inout State) -> Void)?
        /// What the app answers to an action, whether or not it did anything.
        var actionError: AXCallFailure?
        var before: [Call: @Sendable (inout State) -> Void] = [:]
        var beforeEach: [Call: @Sendable (inout State) -> Void] = [:]
        var blockers: [Call: Blocker] = [:]
        /// Thrown once by the next such call.
        var failures: [Call: AXCallFailure] = [:]
        var refusesObservers = false
        /// What the app answers for an attribute that an element does not have, as the live calls get it from the multiple read.
        var absentAnswer = AXError.noValue
        var handlers: [ObjectIdentifier: @Sendable () -> Void] = [:]
        var counts: [Call: Int] = [:]
        /// Attributes and children that were asked for with one question.
        var together = 0
        var pressed: [Int32] = []
        var sets: [Int32] = []
        var setAttributes: [AXSettable] = []
        /// Reads that would reveal something about a secure text field.
        var secretReads = 0
        private var ticks = 0

        mutating func change(_ id: Int32, _ body: (inout FakeElement) -> Void) { body(&elements[id]!) }

        /// The person goes to a window of this app.
        mutating func personEnters(_ window: Int32 = FakeApp.root) { (isFrontmost, focused, main) = (true, window, window) }

        /// The person selects another tab of the leased window, which is a window of its own.
        mutating func switchTab() {
            windows = windows.map { $0 == FakeApp.root ? 70 : $0 }
            (match, isUnselectedTab) = (.notFound, true)
        }

        /// Gives the element a value it never had before.
        mutating func tick(_ id: Int32) {
            ticks += 1
            elements[id]!.value = .number(Double(ticks))
        }

        mutating func replace(_ old: Int32, with new: Int32) {
            elements[new] = elements.removeValue(forKey: old)
            for id in elements.keys { elements[id]!.children = elements[id]!.children.map { $0 == old ? new : $0 } }
        }
    }

    static let root: Int32 = 1
    static let humanWindow: Int32 = 2
    static let pid: Int32 = 100
    static let leased = WindowRef(pid: pid, windowID: 7)
    static let origin = CGPoint(x: 500, y: 30)

    private let state = Mutex(State())
    let observed = Signal()

    init() {
        change { state in
            state.elements[Self.root] = FakeElement(
                attributes: AXAttributes(role: "AXWindow", label: "B", frame: CGRect(origin: Self.origin, size: CGSize(width: 400, height: 300))))
            state.elements[Self.humanWindow] = FakeElement(attributes: AXAttributes(role: "AXWindow", label: "A"))
        }
    }

    /// A plain NSTextView in a scroll view, as run 19 read it on the screen: description and identifier answer kAXErrorFailure, always.
    static let textView: [String: AXError] = ["AXDescription": .failure, "AXIdentifier": .failure]

    static func element(_ id: Int32) -> AXElement { AXElement(AXUIElementCreateApplication(id)) }
    static func window(_ id: Int32) -> AXWindow { AXWindow(element: element(id), title: nil, frame: .zero) }

    static func id(_ element: AXElement) -> Int32 {
        var pid: pid_t = 0
        AXUIElementGetPid(element.raw, &pid)
        return pid
    }

    @discardableResult
    func change<T: Sendable>(_ body: (inout State) -> T) -> T { state.withLock { body(&$0) } }

    var pressed: [Int32] { change { $0.pressed } }
    var sets: [Int32] { change { $0.sets } }
    func count(_ call: Call) -> Int { change { $0.counts[call] ?? 0 } }
    /// Every question to the app.
    var questions: Int { change { $0.counts.values.reduce(0, +) - $0.together } }
    func text(_ id: Int32) -> String? { change { $0.elements[id]?.value?.string } }

    func add(
        _ id: Int32, _ role: String, label: String? = nil, value: AXContent? = nil, to parent: Int32 = FakeApp.root,
        _ configure: (inout FakeElement) -> Void = { _ in }
    ) {
        var element = FakeElement(
            attributes: AXAttributes(role: role, label: label, frame: CGRect(x: 510, y: 50, width: 80, height: 20)), value: value)
        if role == "AXTextArea" { element.answers = Self.textView }
        configure(&element)
        change { state in
            state.elements[id] = element
            state.elements[parent]!.children.append(id)
        }
    }

    func addButton(_ id: Int32, _ label: String?, to parent: Int32 = FakeApp.root) {
        add(id, "AXButton", label: label, to: parent) { $0.canPress = true }
    }

    func addField(_ id: Int32, _ text: String, caret: NSRange?) {
        add(id, "AXTextArea", value: .text(text)) { field in
            field.selection = caret
            field.settable = [.value, .selectedText]
        }
    }

    func addSecureField(_ id: Int32, _ secret: String, to parent: Int32 = FakeApp.root) {
        add(id, "AXTextField", label: "Password", value: .text(secret), to: parent) { field in
            field.attributes.subrole = "AXSecureTextField"
            field.attributes.isSecure = true
            field.settable = [.value, .selectedText]
            field.selection = NSRange(location: 0, length: 0)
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
        let found = try find(element)
        return try Self.answered(found.attributes, absent: change { $0.absentAnswer }, answers: found.answers, texts: found.texts)
    }

    /// What the live calls make of the answers of an app that tells these attributes. What an element lacks of identifier, selected
    /// and expanded is answered as `absent`; the others as no value, because an app that answered a missing subrole with a
    /// failure would show every element as one that may be secure, and nothing of a window.
    static func answered(
        _ stored: AXAttributes, absent: AXError, answers: [String: AXError] = [:], texts: [String: String] = [:]
    ) throws(AXCallFailure) -> AXAttributes {
        func error(_ error: AXError) -> AnyObject {
            var error = error
            return AXValueCreate(.axError, &error)!
        }
        let none = error(.noValue), lacking = error(absent)
        func text(_ text: String?, or other: AnyObject) -> AnyObject { text.map { $0 as NSString } ?? other }
        func flag(_ flag: Bool?) -> AnyObject { flag.map { $0 as NSNumber } ?? lacking }
        var found: [String: AnyObject] = [
            "AXRole": stored.role as NSString,
            "AXSubrole": text(stored.subrole ?? (stored.isSecure ? kAXSecureTextFieldSubrole : nil), or: none),
            "AXTitle": text(stored.label, or: none), "AXDescription": none, "AXTitleUIElement": none, "AXPlaceholderValue": none,
            "AXIdentifier": text(stored.identifier, or: lacking), "AXEnabled": flag(stored.isEnabled), "AXSelected": flag(stored.isSelected),
            "AXExpanded": flag(stored.isExpanded), "AXDisclosing": lacking, "AXPosition": none, "AXSize": none,
        ]
        for (name, answer) in answers { found[name] = error(answer) }
        for (name, text) in texts { found[name] = text as NSString }
        if let frame = stored.frame {
            var origin = frame.origin, size = frame.size
            found["AXPosition"] = AXValueCreate(.cgPoint, &origin)!
            found["AXSize"] = AXValueCreate(.cgSize, &size)!
        }
        var answered = try LiveAccessibilityCalls().labelled(LiveAccessibilityCalls.attributes(from: found), from: found)
        answered.unread.formUnion(stored.unread)
        answered.unanswered.formUnion(stored.unanswered)
        return answered
    }

    func value(of element: AXElement) throws(AXCallFailure) -> AXContent? {
        try enter(.value)
        return try guarded(element).value
    }

    func selection(of element: AXElement) throws(AXCallFailure) -> NSRange? { try guarded(element).selection }

    func children(of element: AXElement, limit: Int) throws(AXCallFailure) -> (elements: [AXElement], isAll: Bool) {
        try enter(.children)
        let children = try guarded(element).children
        return (children.prefix(limit).map(Self.element), children.count <= limit)
    }

    func attributesAndChildren(of element: AXElement, limit: Int) throws(AXCallFailure) -> (attributes: AXAttributes, children: AXChildren?) {
        let attributes = try attributes(of: element)
        guard !attributes.isSecure else { return (attributes, nil) }
        change { $0.together += 1 }
        return (attributes, Result { () throws(AXCallFailure) in try children(of: element, limit: limit) })
    }

    private func guarded(_ element: AXElement) throws(AXCallFailure) -> FakeElement {
        let found = try find(element)
        if found.attributes.isSecure { change { $0.secretReads += 1 } }
        return found
    }

    func canPress(_ element: AXElement) throws(AXCallFailure) -> Bool {
        try enter(.canPress)
        return try find(element).canPress
    }
    func canSet(_ attribute: AXSettable, of element: AXElement) throws(AXCallFailure) -> Bool {
        try enter(.canSet)
        return try find(element).settable.contains(attribute)
    }
    func element(_ link: AXLink, of element: AXElement) throws(AXCallFailure) -> AXElement? {
        let found = try find(element)
        guard link == .parent, found.links[link] == nil else { return found.links[link].map(Self.element) }
        let id = Self.id(element)
        return change { $0.elements.first { $0.value.children.contains(id) }?.key }.map(Self.element)
    }
    func focusedWindow(pid: Int32) throws(AXCallFailure) -> AXElement? {
        try enter(.focusedWindow)
        return change { $0.focused }.map(Self.element)
    }
    func mainWindow(pid: Int32) throws(AXCallFailure) -> AXElement? {
        try enter(.mainWindow)
        return change { $0.main }.map(Self.element)
    }
    func windows(pid: Int32) throws(AXCallFailure) -> [AXElement] {
        try enter(.windows)
        return change { $0.windows }.map(Self.element)
    }
    func focusedElement(pid: Int32) throws(AXCallFailure) -> AXElement? { change { $0.focusedElement }.map(Self.element) }
    func element(at point: CGPoint, pid: Int32) throws(AXCallFailure) -> AXElement? {
        change { state in
            state.askedPoint = point
            return state.hit
        }.map(Self.element)
    }
    func selectedRows(of list: AXElement, limit: Int) throws(AXCallFailure) -> [AXElement] {
        try enter(.selectedRows)
        let id = Self.id(list)
        return change { state in
            let rows = (state.elements[id]?.children ?? []).filter { state.elements[$0]?.attributes.isSelected == true }
            return rows.prefix(limit).map(Self.element)
        }
    }

    func isModal(_ window: AXElement) throws(AXCallFailure) -> Bool { change { $0.modal.contains(Self.id(window)) } }

    func isFrontmost(pid: Int32) throws(AXCallFailure) -> Bool {
        guard !change({ $0.hasQuit }) else { throw .invalidElement }
        return change { $0.isFrontmost }
    }

    func press(_ element: AXElement) throws(AXCallFailure) {
        try enter(.press)
        _ = try find(element)
        let id = Self.id(element)
        let error = change { state in
            state.pressed.append(id)
            state.onPress(id, &state)
            return state.actionError
        }
        if let error { throw error }
    }

    func set(_ attribute: AXSettable, to content: AXContent, of element: AXElement) throws(AXCallFailure) {
        try enter(.set)
        _ = try find(element)
        let id = Self.id(element)
        let error = change { state in
            state.sets.append(id)
            state.setAttributes.append(attribute)
            if let onSet = state.onSet {
                onSet(id, attribute, content, &state)
            } else {
                if attribute == .main { state.main = id }
                state.change(id) { $0.apply(attribute, content) }
            }
            return state.actionError
        }
        if let error { throw error }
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

    func isListed(_ window: WindowRef) -> Bool { change { $0.isListed } }
    func isWaitingToBeShown(_ window: WindowRef) -> Bool { change { $0.isWaitingToBeShown } }
    func isUnselectedTab(_ window: WindowRef) async -> Bool { change { $0.isUnselectedTab } }
}

private final class FakeObservation: Sendable {
    private let app: FakeApp

    init(app: FakeApp) { self.app = app }

    deinit {
        let id = ObjectIdentifier(self)
        app.change { _ = $0.handlers.removeValue(forKey: id) }
    }
}

extension FakeElement {
    mutating func apply(_ attribute: AXSettable, _ content: AXContent) {
        switch attribute {
        case .value: value = content
        case .selected: attributes.isSelected = true
        case .main: break
        case .selectedText:
            let text = (value?.string ?? "") as NSString
            let range = selection ?? NSRange(location: text.length, length: 0)
            value = .text(text.replacingCharacters(in: range, with: content.string))
            selection = NSRange(location: range.location + (content.string as NSString).length, length: 0)
        }
    }
}

/// The driver over a fake app. The human is in another app, and the leased window is the main one of its own.
struct Harness: Sendable {
    static let seat = SeatID(slot: 0, serial: 1)
    static let otherSeat = SeatID(slot: 1, serial: 2)
    static let timeout = Duration.seconds(10)

    let app: FakeApp
    let clock = FakeClock()
    let focus = FakeFocus(.window(WindowRef(pid: 999, windowID: 1)))
    let validity = FakeValidity()
    let lanes: ProcessLanes
    let driver: AccessibilityDriver

    init(limits: WindowTree.Limits = WindowTree.Limits()) {
        let app = FakeApp()
        self.init(app: app, calls: app, windows: app, limits: limits)
    }

    /// For calls that reach `app` through something in between.
    init(
        app: FakeApp, calls: any AccessibilityCalls, windows: any WindowLocating, limits: WindowTree.Limits = WindowTree.Limits(),
        makesWindowMain: Bool = false
    ) {
        self.app = app
        lanes = ProcessLanes(clock: clock)
        driver = AccessibilityDriver(calls: calls, windows: windows, focus: focus, lanes: lanes, clock: clock, limits: limits,
            makesWindowMain: makesWindowMain)
    }

    /// The human types in another window of the leased app.
    func putPersonIntoTheSameApp() {
        focus.move(to: .window(WindowRef(pid: FakeApp.pid, windowID: 1)))
        app.change { $0.personEnters(FakeApp.humanWindow) }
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

    func start(_ intent: Intent, plan: HumanGuard.Plan = .verifyOnly, mustBeUnchanged: Bool = false) -> Task<Result<Delivery, ActionError>, Never> {
        Task.detached { [self] in
            let permit = ActionPermit(
                seat: Self.seat, window: FakeApp.leased, guardPlan: plan, epoch: 1, deadline: clock.now + Self.timeout,
                textsMustBeUnchanged: mustBeUnchanged, validity: validity)
            do throws(ActionError) {
                return .success(try await driver.perform(intent, permit: permit))
            } catch {
                return .failure(error)
            }
        }
    }

    func perform(
        _ intent: Intent, plan: HumanGuard.Plan = .verifyOnly, mustBeUnchanged: Bool = false
    ) async throws -> Result<Delivery, ActionError> {
        try await end(start(intent, plan: plan, mustBeUnchanged: mustBeUnchanged))
    }

    /// How `intent` ends through `other`, a driver over the same fake app, for example one with a trail. Nil when it was delivered.
    func attempt(_ intent: Intent, with other: AccessibilityDriver) async throws -> ActionError? {
        try await within { [self] in
            let permit = ActionPermit(
                seat: Self.seat, window: FakeApp.leased, guardPlan: .verifyOnly, epoch: 1, deadline: clock.now + Self.timeout,
                textsMustBeUnchanged: false, validity: validity)
            do throws(ActionError) {
                _ = try await other.perform(intent, permit: permit)
                return nil as ActionError?
            } catch { return error }
        }
    }

    func end(_ task: Task<Result<Delivery, ActionError>, Never>) async throws -> Result<Delivery, ActionError> {
        try await within { await task.value }
    }

    func signals(_ ref: ElementRef) async throws -> TargetSignals { try await signals(for: .element(ref)) }

    func signals(for target: Target?) async throws -> TargetSignals {
        try await within { [driver] in try await driver.signals(for: target, in: FakeApp.leased) }
    }

    /// Returns once a release waits for a step. One that does not wait never gets here.
    func releaseIsWaiting() async throws {
        try await within { [driver] in
            while !driver.steps.isReleasing(Self.seat) {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
    }

    func release() async throws { try await within { [driver] in await driver.releaseAll(seat: Self.seat) } }
}

extension Result where Success == Delivery, Failure == ActionError {
    var isVerified: Bool {
        guard case .success(let delivery) = self, case .verified = delivery.proof else { return false }
        return true
    }

    var isUnverified: Bool {
        guard case .success(let delivery) = self, case .unverified = delivery.proof else { return false }
        return true
    }

    /// What the receipt would say was seen.
    var summary: String? {
        switch self {
        case .success(let delivery):
            switch delivery.proof {
            case .verified(let seen), .unverified(let seen): seen.summary
            }
        case .failure(.dispatchedUnverified(let seen)): seen.summary
        case .failure: nil
        }
    }

    var report: HumanGuard.Report? { try? get().guardReport }

    var error: ActionError? {
        guard case .failure(let error) = self else { return nil }
        return error
    }
}
