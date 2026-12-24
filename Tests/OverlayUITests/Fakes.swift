import CoreGraphics
import Foundation
import SeatEngine
import Synchronization
import Testing
@_spi(PermitMint) import SeatCore
@testable import OverlayUI

struct TimedOut: Error {}

/// Bounds a test await even when the operation ignores cancellation. Real time is only the
/// safety limit; no test relies on it passing.
func within<T: Sendable>(_ seconds: Int = 10, _ operation: @escaping @Sendable () async -> T) async throws -> T {
    let (results, continuation) = AsyncStream<T?>.makeStream()
    let work = Task { continuation.yield(await operation()) }
    let timer = Task {
        guard (try? await Task.sleep(for: .seconds(seconds))) != nil else { return }
        continuation.yield(nil)
    }
    defer {
        work.cancel()
        timer.cancel()
    }
    for await result in results {
        guard let result else { break }
        return result
    }
    throw TimedOut()
}

/// Counts occurrences and lets a test wait for the n-th one.
final class Counter: Sendable {
    private let state = Mutex<(count: Int, waiters: [(Int, CheckedContinuation<Void, Never>)])>((0, []))

    var count: Int { state.withLock { $0.count } }

    func add() {
        let ready = state.withLock { state in
            state.count += 1
            let ready = state.waiters.filter { $0.0 <= state.count }
            state.waiters.removeAll { $0.0 <= state.count }
            return ready.map(\.1)
        }
        for waiter in ready { waiter.resume() }
    }

    func wait(for count: Int = 1) async throws {
        try await within {
            await withCheckedContinuation { continuation in
                let reached = self.state.withLock { state in
                    if state.count < count { state.waiters.append((count, continuation)) }
                    return state.count >= count
                }
                if reached { continuation.resume() }
            }
        }
    }
}

final class FakeClock: EngineClock {
    private struct State {
        var now = Moment(sinceOrigin: .zero)
        var sleepers: [UInt64: (deadline: Moment, continuation: CheckedContinuation<Void, any Error>)] = [:]
        var cancelled: Set<UInt64> = []
        var next: UInt64 = 0
    }

    private let state = Mutex(State())

    var now: Moment { state.withLock { $0.now } }

    func sleep(until deadline: Moment) async throws {
        let id = state.withLock { state in
            state.next += 1
            return state.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let immediate: Result<Void, any Error>? = state.withLock { state in
                    if state.cancelled.remove(id) != nil { return .failure(CancellationError()) }
                    if deadline <= state.now { return .success(()) }
                    state.sleepers[id] = (deadline, continuation)
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            let sleeper = state.withLock { state in
                let sleeper = state.sleepers.removeValue(forKey: id)
                if sleeper == nil { state.cancelled.insert(id) }
                return sleeper?.continuation
            }
            sleeper?.resume(throwing: CancellationError())
        }
    }

    /// A sleeper that registers later with an earlier deadline returns at once.
    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now = state.now + duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.continuation)
        }
        for continuation in due { continuation.resume() }
    }
}

/// Every deadline is over at once, for tests in which time does not matter.
struct InstantClock: EngineClock {
    let now = Moment(sinceOrigin: .zero)

    func sleep(until deadline: Moment) async throws {
        await Task.yield()
        try Task.checkCancellation()
    }
}

@MainActor
final class FakeDirectory: SeatDirectory {
    var names: [SeatID: String] = [:]
    var windows: [WindowRef: WindowDescription] = [
        Fixture.window: WindowDescription(appName: "Editor", title: "Notes", frame: CGRect(x: 100, y: 100, width: 400, height: 300)),
    ]
    var elements: [ElementRef: WindowPoint] = [:]

    func name(of seat: SeatID) -> String? { names[seat] }
    func describe(_ window: WindowRef) -> WindowDescription? { windows[window] }
    func location(of element: ElementRef, in window: WindowRef) -> WindowPoint? { elements[element] }
}

@MainActor
final class FakeTicker: FrameTicker {
    private(set) var starts: [CGDirectDisplayID] = []
    private var onFrame: (@MainActor (Double) -> Void)?

    var isRunning: Bool { onFrame != nil }

    func start(on display: CGDirectDisplayID, onFrame: @escaping @MainActor (Double) -> Void) {
        starts.append(display)
        self.onFrame = onFrame
    }

    func stop() { onFrame = nil }

    func tick(_ time: Double) { onFrame?(time) }
}

@MainActor
final class FakeCursorSurface: CursorSurface {
    let style: CursorStyle
    private(set) var tip: CGPoint?
    private(set) var placement: CursorPlacement?
    private(set) var isClosed = false
    private(set) var shows = 0

    init(style: CursorStyle) { self.style = style }

    var tag: CGRect? {
        guard let tip, let placement else { return nil }
        return placement.tag.offsetBy(dx: tip.x, dy: tip.y)
    }

    func show(at tip: CGPoint, placement: CursorPlacement) {
        self.tip = tip
        self.placement = placement
        shows += 1
    }

    func hide() { tip = nil }
    func close() { isClosed = true }
}

@MainActor
final class DeckHarness {
    let ticker = FakeTicker()
    var displays = [Fixture.display]
    var reduceMotion = false
    private(set) var surfaces: [FakeCursorSurface] = []
    private(set) var deck: CursorDeck!

    init() {
        deck = CursorDeck(
            ticker: ticker, displays: { [unowned self] in displays }, reduceMotion: { [unowned self] in reduceMotion },
            measure: { _ in 60 },
            makeSurface: { [unowned self] style in
                let surface = FakeCursorSurface(style: style)
                surfaces.append(surface)
                return surface
            }
        )
    }

    func surface(slot: Int) -> FakeCursorSurface? { surfaces.last { $0.style.slot == slot && !$0.isClosed } }

    func place(_ seat: SeatID, at point: CGPoint?) {
        deck.place(seat, style: CursorStyle(slot: seat.slot, name: "Agent"), at: point)
    }
}

@MainActor
final class FakePromptSurface: PromptSurface {
    let shown = Counter()
    private(set) var history: [(id: UInt64, subject: PromptSubject)] = []
    private(set) var isVisible = false

    var current: UInt64 { history.last?.id ?? 0 }

    func show(_ subject: PromptSubject, id: UInt64) {
        history.append((id, subject))
        isVisible = true
        shown.add()
    }

    func hide() { isVisible = false }
}

/// The engine's state as its events describe it.
struct EngineTruth: Sendable {
    private var position: UInt64 = 0
    private var isStopped = false
    private var stopEpoch: UInt64 = 0
    private var seats: [SeatID: (lease: WindowRef?, action: IntentKind?)] = [:]
    private var stuck: [WindowRef: Set<BackendKind>] = [:]

    mutating func apply(_ event: CursorEvent) -> CursorUpdate {
        position += 1
        switch event {
        case .opened(let seat): seats[seat] = (nil, nil)
        case .closed(let seat): seats[seat] = nil
        case .leased(let seat, let window): seats[seat] = (window, nil)
        case .acting(let seat, let window, let kind, _, _): seats[seat] = (window, kind)
        case .finished(let receipt): seats[receipt.seat]?.action = nil
        case .stopped(let epoch): (isStopped, stopEpoch) = (true, epoch)
        case .resumed: isStopped = false
        case .inputStuck(let window, let unreleased): stuck[window] = unreleased
        }
        return CursorUpdate(position: position, event: event)
    }

    mutating func stop() { _ = apply(.stopped(epoch: stopEpoch + 1)) }

    var snapshot: EngineSnapshot {
        EngineSnapshot(
            position: position, isStopped: isStopped, stopEpoch: stopEpoch,
            seats: seats.sorted { $0.key.slot < $1.key.slot }.map { .init(id: $0, lease: $1.lease, runningAction: $1.action) },
            stuckInput: stuck
        )
    }
}

final class FakeControl: SeatControl {
    private struct State {
        var truth = EngineTruth()
        var calls: [String] = []
    }

    private let state = Mutex(State())
    let stopped = Counter()
    let resumed = Counter()
    let asked = Counter()
    private let updates: AsyncStream<CursorUpdate>
    private let send: AsyncStream<CursorUpdate>.Continuation

    init() { (updates, send) = AsyncStream.makeStream() }

    var calls: [String] { state.withLock { $0.calls } }

    /// The change happens in the engine and reaches the overlay as an event.
    func emit(_ event: CursorEvent) { send.yield(change(event)) }

    /// The change happens in the engine only.
    func change(_ event: CursorEvent) -> CursorUpdate { state.withLock { $0.truth.apply(event) } }

    var truth: EngineSnapshot { state.withLock { $0.truth.snapshot } }

    func stopAll() async {
        state.withLock {
            $0.calls.append("stop")
            $0.truth.stop()
        }
        stopped.add()
    }

    func resume() async {
        state.withLock {
            $0.calls.append("resume")
            _ = $0.truth.apply(.resumed)
        }
        resumed.add()
    }

    func snapshot() async -> EngineSnapshot {
        asked.add()
        return truth
    }

    func cursorEvents() -> AsyncStream<CursorUpdate> { updates }
}

/// The human works in no window at all.
struct NoFocus: HumanFocusSource {
    func trail(since mark: HumanFocusMark?) -> HumanFocusTrail { HumanFocusLog(.noKeyWindow(frontApp: nil)).trail(since: mark) }
}

/// The system's clocks as the hardware check reads them.
final class FakeHardware: Sendable {
    private let state = Mutex<(uptime: TimeInterval, lastClick: TimeInterval?)>((1000, nil))

    var policy: HardwareInputPolicy {
        HardwareInputPolicy(
            uptime: { self.state.withLock { $0.uptime } },
            timeSince: { _ in self.state.withLock { state in state.lastClick.map { state.uptime - $0 } } }
        )
    }

    func pass(_ seconds: TimeInterval) { state.withLock { $0.uptime += seconds } }

    /// Either half of a real click: the hardware input state sees it too.
    func click() -> InputFacts {
        state.withLock { state in
            state.lastClick = state.uptime
            return InputFacts(sourcePID: 0, sourceStateID: 1, userData: 0, timestamp: state.uptime)
        }
    }

    /// An event whose own fields all claim to be a device's.
    func forgedClick() -> InputFacts {
        InputFacts(sourcePID: 0, sourceStateID: 1, userData: 0, timestamp: state.withLock { $0.uptime })
    }

    func postedClick() -> InputFacts {
        InputFacts(sourcePID: 4242, sourceStateID: 0, userData: 0, timestamp: state.withLock { $0.uptime })
    }
}

@MainActor
final class PromptHarness {
    let clock = FakeClock()
    let surface = FakePromptSurface()
    let hardware = FakeHardware()
    let center: PromptCenter

    init() {
        center = PromptCenter(clock: clock, timeout: .seconds(60), engineTimeout: .seconds(60), policy: hardware.policy, surface: surface)
    }

    /// Starts a request and returns once it is waiting for an answer.
    func ask(_ subject: PromptSubject = .action(Fixture.request)) async throws -> Task<PromptAnswer, Never> {
        let before = center.openRequests
        let started = Counter()
        let task = Task {
            started.add()
            return await center.answer(subject)
        }
        // The task runs on this actor up to the point where the request is queued.
        try await started.wait()
        try #require(center.openRequests == before + 1)
        return task
    }

    func click(_ choice: PromptChoice, prompt: UInt64? = nil, input: InputFacts? = nil) {
        let prompt = prompt ?? surface.current
        center.mouseDown(choice, prompt: prompt, input: input ?? hardware.click())
        center.mouseUp(choice, prompt: prompt, input: input ?? hardware.click())
    }

    /// Returns once every timer that was running has ended; cancelled ones end by themselves.
    func timersEnd() async throws {
        for timer in center.timers.values { try await within { await timer.value } }
    }

    /// Past the time in which clicks still count as aimed at something else.
    func settle() { hardware.pass(1) }
}

@MainActor
final class FakeRegistrar: HotKeyRegistrar {
    var taken: Set<KeyCombination> = []
    private(set) var registered: KeyCombination?
    private var onPress: (@MainActor () -> Void)?

    func register(_ combination: KeyCombination, onPress: @escaping @MainActor () -> Void) -> Bool {
        guard !taken.contains(combination) else { return false }
        registered = combination
        self.onPress = onPress
        return true
    }

    func unregister() {
        registered = nil
        onPress = nil
    }

    func press() { onPress?() }
}

@MainActor
final class FakePermissionAccess: PermissionAccess {
    var granted: Set<Permission> = []
    private(set) var requests: [Permission] = []
    private(set) var settings: [Permission] = []

    func isGranted(_ permission: Permission) -> Bool { granted.contains(permission) }
    func request(_ permission: Permission) { requests.append(permission) }
    func openSettings(_ permission: Permission) { settings.append(permission) }
}

enum Fixture {
    static let window = WindowRef(pid: 200, windowID: 10)
    static let otherWindow = WindowRef(pid: 200, windowID: 11)
    static let display = Display(
        id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visibleFrame: CGRect(x: 0, y: 30, width: 1440, height: 800)
    )
    static let secondDisplay = Display(
        id: 2, frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080), visibleFrame: CGRect(x: 1440, y: 30, width: 1920, height: 1050)
    )
    /// The smallest scaled resolution of a current Mac laptop, less the menu bar and a large Dock.
    static let smallestDisplay = Display(
        id: 3, frame: CGRect(x: 0, y: 0, width: 1024, height: 640), visibleFrame: CGRect(x: 0, y: 38, width: 1024, height: 512)
    )
    static let request = request(label: "Send")

    static func app(_ signer: ProgramSigner, name: String? = "Tool", path: String? = nil) -> ConnectingApp {
        ConnectingApp(signer: signer, claimedName: name, path: path)
    }

    static func seat(_ slot: Int, serial: UInt64? = nil) -> SeatID { SeatID(slot: slot, serial: serial ?? UInt64(slot + 1)) }

    static func request(label: String?, slot: Int = 0) -> ConfirmationRequest {
        ConfirmationRequest(seat: seat(slot), window: window, intent: .click, reason: .risk(.risky), label: label)
    }

    static func receipt(_ seat: SeatID, _ outcome: ActionReceipt.Outcome) -> ActionReceipt {
        ActionReceipt(
            seat: seat, intent: .click, outcome: outcome, backend: .cdp, proximity: .otherApp, guardReport: .clean, unreleased: []
        )
    }

    static func acting(_ seat: SeatID, _ target: Target?, _ kind: IntentKind = .click) -> CursorEvent {
        .acting(seat, window, kind, target, .cdp)
    }
}
