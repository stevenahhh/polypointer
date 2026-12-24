import CoreGraphics
import Dispatch
import SeatCore
import Synchronization
import SystemKit

/// The cursor and the buttons that a takeover uses.
public protocol PointerHands: Sendable {
    var cursor: CGPoint? { get }
    /// Without an event. Returns whether the cursor is there.
    func returnCursor(to point: CGPoint) -> Bool
    /// Posts the event that lets go, where the cursor is, with the tag of the app.
    func letGo(_ input: HeldInput)
}

public struct SystemPointerHands: PointerHands {
    private let tag: Int64

    public init(tag: Int64) { self.tag = tag }

    public var cursor: CGPoint? { SystemReleasingHands.cursor }

    public func returnCursor(to point: CGPoint) -> Bool {
        guard CGWarpMouseCursorPosition(point) == .success else { return false }
        // Otherwise the system ignores the mouse of the person for a quarter of a second after the jump.
        CGAssociateMouseAndMouseCursorPosition(1)
        return true
    }

    public func letGo(_ input: HeldInput) { SystemReleasingHands().letGo(input, in: .session, tag: tag) }
}

/// Keeps what the takeover does to the focus apart from what the person does.
public protocol TakeoverFocus: Sendable {
    func beginTakeover() -> Bool
    /// Whether the focus is where it was.
    func endTakeover() -> Bool
}

extension HumanFocusMonitor: TakeoverFocus {}

/// The plan `takeOverPointer`: one gesture with the cursor of the person, which they approved just before.
///
/// It does not start while the person presses anything, composes text or types into a secure field, or while
/// any of that is not known. Their first input ends it: nothing more is posted, what it holds down is let
/// go and the cursor returns to where it was. Then the action is never `done`.
public final class PointerTakeover: Sendable {
    static let answerTimeout = Duration.seconds(1)

    private let hands: any PointerHands
    private let person: any PersonInput
    private let monitor: any PersonMonitor
    private let holds: any HoldReporting
    private let focus: any TakeoverFocus
    private let clock: any EngineClock
    /// There is one cursor, so there is one gesture at a time.
    private let current = Mutex<PointerGesture?>(nil)

    public init(
        hands: any PointerHands, person: any PersonInput, monitor: any PersonMonitor, holds: any HoldReporting,
        focus: any TakeoverFocus, clock: any EngineClock
    ) {
        (self.hands, self.person, self.monitor) = (hands, person, monitor)
        (self.holds, self.focus, self.clock) = (holds, focus, clock)
    }

    /// Whether to offer it at all. It waits for nothing.
    public var isAvailable: Bool { holds.isAvailable }

    /// Runs `body` once, which posts only through the gesture. The report goes into the `Delivery`.
    public func run<T: Sendable>(
        _ permit: borrowing ActionPermit,
        _ body: @Sendable (PointerGesture, borrowing ActionPermit) async throws(ActionError) -> T
    ) async throws(ActionError) -> (T, HumanGuard.Report) {
        guard permit.guardPlan == .takeOverPointer, isAvailable else { throw .notDispatched(.unsupported) }
        guard let start = hands.cursor else { throw .notDispatched(.humanPresent) }
        let gesture = PointerGesture(seat: permit.seat, start: start, hands: hands, person: person, holds: holds, clock: clock)
        guard current.withLock({ running in
            guard running == nil else { return false }
            running = gesture
            return true
        }) else { throw .notDispatched(.unsupported) }
        defer { current.withLock { $0 = nil } }

        // Watched first and looked at second, so nothing falls between the two.
        guard let watch = monitor.watch({ gesture.cut($0 == .input ? .person : .unseen) }) else { throw .notDispatched(.permissionMissing) }
        defer { watch.stop() }
        gesture.watch(with: watch)
        let holdWatch = holds.whenLost { gesture.cut(.unguarded) }
        defer { holdWatch.stop() }
        guard await isComposing() == false, person.isPressing == false, !gesture.isOver else {
            _ = gesture.end(.finished)
            throw .notDispatched(.humanPresent)
        }
        guard gesture.take(focus) else {
            _ = gesture.end(.finished)
            throw .notDispatched(.unsupported)
        }
        let result: Result<T, ActionError>
        do throws(ActionError) { result = .success(try await body(gesture, permit)) } catch { result = .failure(error) }
        let ending = gesture.end(.finished)

        switch ending.cause {
        case .released: throw .stopped
        case .person, .unseen, .unguarded:
            guard ending.posted > 0 else { throw .notDispatched(ending.cause == .unguarded ? .unsupported : .humanPresent) }
            let why = switch ending.cause {
            case .person: "the person used the mouse or the keyboard"
            case .unseen: "input of the person could not be seen"
            default: "nobody would have let go after a crash"
            }
            throw .dispatchedUnverified(Observation("stopped, because \(why)"))
        case .finished:
            var left: Set<Disturbance> = ending.focusStayed ? [] : [.keyWindow]
            if !ending.cursorReturned { left.insert(.systemCursor) }
            // The engine may try another way after `notDispatched`, so it must be true of the whole gesture.
            if case .failure(.notDispatched) = result, ending.posted > 0 {
                throw .dispatchedUnverified(Observation("only a part of the gesture was posted"))
            }
            return (try result.get(), left.isEmpty ? .restored : .violated(left))
        }
    }

    /// Nil also when there is no answer in time, because the question waits for the main thread, which can hang.
    private func isComposing() async -> Bool? {
        let end = clock.now + Self.answerTimeout
        let (answers, answer) = AsyncStream.makeStream(of: Bool?.self)
        Task { [person] in answer.yield(await person.isComposing()) }
        let timer = Task { [clock] in
            try? await clock.sleep(until: end)
            answer.yield(nil)
        }
        defer { timer.cancel() }
        for await first in answers { return first }
        return nil
    }

    /// For `InputBackend.releaseAll`. Returns after everything was let go and the cursor is back.
    public func releaseAll(seat: SeatID) {
        guard let gesture = current.withLock({ $0 }), gesture.seat == seat else { return }
        _ = gesture.end(.released)
    }
}

/// One running takeover. Every event goes through `post`, `press` or `letGo`.
public final class PointerGesture: Sendable {
    enum Cause: UInt8, Sendable { case finished, person, unseen, unguarded, released }

    struct Ending: Sendable {
        let cause: Cause
        let posted: Int
        let focusStayed: Bool
        let cursorReturned: Bool
    }

    private struct State {
        var held: [(input: HeldInput, id: HoldID)] = []
        var posted = 0
        var ending: Ending?
        var watch: (any PersonWatch)?
        var focus: (any TakeoverFocus)?
    }

    /// Longer than the action may take, because the app lets go by itself first.
    private static let grace = Duration.seconds(1)

    let seat: SeatID
    private let start: CGPoint
    private let hands: any PointerHands
    private let person: any PersonInput
    private let holds: any HoldReporting
    private let clock: any EngineClock
    private let state = Mutex(State())
    /// Why the event tap ended it. Set there, before anything else happens; `finished` until then.
    private let cut = Atomic(Cause.finished.rawValue)
    private let queue = DispatchQueue(label: "PointerTakeover", qos: .userInteractive)

    init(
        seat: SeatID, start: CGPoint, hands: any PointerHands, person: any PersonInput, holds: any HoldReporting,
        clock: any EngineClock
    ) {
        (self.seat, self.start, self.hands) = (seat, start, hands)
        (self.person, self.holds, self.clock) = (person, holds, clock)
    }

    /// For an event that holds nothing down, such as a movement. `event` posts it, at once and with the tag
    /// of the app, and does nothing else. It is not called after the gesture has ended.
    public func post(_ permit: borrowing ActionPermit, _ event: () -> Void) throws(ActionError) {
        try deliver(permit, holding: nil, event)
    }

    /// Presses a button or key, after the watchdog knows of it. `event` is as in `post`.
    public func press(_ input: HeldInput, _ permit: borrowing ActionPermit, _ event: () -> Void) async throws(ActionError) {
        let left = permit.deadline.sinceOrigin - clock.now.sinceOrigin
        guard let id = await holds.willHold(input, in: .session, for: max(.zero, left) + Self.grace) else {
            throw .notDispatched(.unsupported)
        }
        do throws(ActionError) { try deliver(permit, holding: (input, id), event) } catch {
            holds.didRelease(id)
            throw error
        }
    }

    /// Lets go of it. This needs no permission, and does nothing if it was let go already.
    public func letGo(_ input: HeldInput) {
        let id: HoldID? = state.withLock { state in
            guard let index = state.held.lastIndex(where: { $0.input == input }) else { return nil }
            if !person.holds(input) { hands.letGo(input) }
            return state.held.remove(at: index).id
        }
        if let id { holds.didRelease(id) }
    }

    func watch(with watch: any PersonWatch) { state.withLock { $0.watch = watch } }

    /// False when the gesture has ended already or the focus cannot be kept apart.
    func take(_ focus: any TakeoverFocus) -> Bool {
        state.withLock { state in
            guard state.ending == nil, focus.beginTakeover() else { return false }
            state.focus = focus
            return true
        }
    }

    var isOver: Bool { cutCause != .finished || state.withLock { $0.ending != nil } }

    private var cutCause: Cause { Cause(rawValue: cut.load(ordering: .acquiring)) ?? .unseen }

    /// Called by the event tap, so it leaves the rest to another thread.
    func cut(_ cause: Cause) {
        let (isFirst, _) = cut.compareExchange(expected: Cause.finished.rawValue, desired: cause.rawValue, ordering: .acquiringAndReleasing)
        if isFirst { queue.async { [self] in _ = end(cause) } }
    }

    /// The first call lets go of everything and returns the cursor; later ones return what it found.
    func end(_ cause: Cause) -> Ending {
        let (ending, released) = state.withLock { state -> (Ending, [HoldID]) in
            if let ending = state.ending { return (ending, []) }
            for held in state.held.reversed() where !person.holds(held.input) { hands.letGo(held.input) }
            // Here and not when the gesture notices, because from now on the person moves the focus.
            let focusStayed = state.focus?.endTakeover() ?? true
            // A signal of the person can be on its way to this lock.
            var cause = cause == .finished ? cutCause : cause
            if cause == .finished, !holds.isAvailable { cause = .unguarded }
            let ending = Ending(
                cause: cause, posted: state.posted, focusStayed: focusStayed,
                cursorReturned: state.posted == 0 || hands.returnCursor(to: start)
            )
            state.ending = ending
            defer { state.held = [] }
            return (ending, state.held.map(\.id))
        }
        for id in released { holds.didRelease(id) }
        return ending
    }

    private func deliver(
        _ permit: borrowing ActionPermit, holding: (input: HeldInput, id: HoldID)?, _ event: () -> Void
    ) throws(ActionError) {
        let isSeen = state.withLock { $0.watch?.isSeeing ?? false } && !person.isSecureInputOn
        if !isSeen { cut(.unseen) }
        if !holds.isAvailable { cut(.unguarded) }
        guard !isOver else { throw .stopped }
        // Without the lock, because the engine asks the backend from inside this call.
        try permit.authorize()
        // An event that was authorized before the end is posted before anything is let go, or never.
        let isPosted = state.withLock { state in
            guard state.ending == nil, cutCause == .finished else { return false }
            state.posted += 1
            if let holding { state.held.append(holding) }
            event()
            return true
        }
        guard isPosted else { throw .stopped }
    }
}
