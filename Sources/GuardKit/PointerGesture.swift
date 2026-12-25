import CoreGraphics
import Dispatch
import SeatCore
import Synchronization
import SystemKit

/// One running takeover. Every event goes through `post`, `press` or `letGo`.
public final class PointerGesture: Sendable {
    enum Cause: Sendable { case finished, person, unseen, unguarded, moved, overdue, released }

    struct Ending: Sendable {
        let cause: Cause
        let posted: Int
        var focusStayed = false
        var cursorReturned = false
        /// False when an event still hangs. What is held is then let go as soon as it returns.
        var isComplete = false
    }

    private struct Held {
        let input: HeldInput
        let id: HoldID
        /// Where a button was pressed.
        let place: CGPoint?
    }

    private struct State {
        var held: [Held] = []
        /// What the watchdog still takes for held, also while a release hangs.
        var known: Set<HoldID> = []
        /// End the gesture when a button is down for too long.
        var timers: [HoldID: Task<Void, Never>] = [:]
        var posted = 0
        /// Nothing is posted once this is set, and the first cause stays.
        var cause: Cause?
        var ending: Ending?
        var watch: (any PersonWatch)?
        var focus: (any TakeoverFocus)?
    }

    /// Longer than the action may take, because the app lets go by itself first.
    private static let grace = Duration.seconds(1)
    /// How long a button is down at most. A click takes a few milliseconds, and the longer it is, the likelier the
    /// hand of the person moves meanwhile. Apps take half a second for a long press, which is not offered.
    private static let pressLimit = Duration.milliseconds(200)
    /// After any ending, how long the watchdog leaves the release to this app, which hangs if it takes that long.
    static let hurry = Duration.milliseconds(250)

    let seat: SeatID
    private let window: WindowRef
    private let start: CGPoint
    private let hands: any PointerHands
    private let person: any PersonInput
    private let holds: any HoldReporting
    private let target: any PointerTarget
    private let clock: any EngineClock
    private let releaseLimit: DispatchTimeInterval
    private let state = Mutex(State())
    /// Taken while an event goes out, because an event can hang. `state` is never locked for that long.
    private let turn = DispatchSemaphore(value: 1)
    /// Does every release, so whoever asks for one can stop waiting.
    private let queue = DispatchQueue(label: "PointerTakeover", qos: .userInteractive)

    init(
        seat: SeatID, window: WindowRef, start: CGPoint, hands: any PointerHands, person: any PersonInput,
        holds: any HoldReporting, target: any PointerTarget, clock: any EngineClock, releaseLimit: DispatchTimeInterval
    ) {
        (self.seat, self.window, self.start, self.hands) = (seat, window, start, hands)
        (self.person, self.holds, self.target) = (person, holds, target)
        (self.clock, self.releaseLimit) = (clock, releaseLimit)
    }

    /// For a movement. Everything else is refused, and so is a movement that would drag. `texts` is the answer of the
    /// driver, here and in `press`: nothing here reads the texts around a target.
    public func post(_ permit: borrowing ActionPermit, texts: TextsLook, _ event: CGEvent) throws(ActionError) {
        guard event.kind == .move else { throw .notDispatched(.unsupported) }
        try deliver(permit, texts, holding: nil, event)
    }

    /// Presses a button or key, after the watchdog knows of it.
    public func press(
        _ input: HeldInput, _ permit: borrowing ActionPermit, texts: TextsLook, _ event: CGEvent
    ) async throws(ActionError) {
        guard case .press(let pressed) = event.kind, pressed.isSame(as: input) else { throw .notDispatched(.unsupported) }
        let left = permit.deadline.sinceOrigin - clock.now.sinceOrigin
        let isButton = if case .button = input { true } else { false }
        let limit = isButton ? Self.pressLimit + Self.hurry : max(.zero, left) + Self.grace
        guard let id = await holds.willHold(input, in: .session, for: limit) else { throw .notDispatched(.unsupported) }
        // Before the event, because that can hang too.
        if isButton { startTimer(id) }
        do throws(ActionError) { try deliver(permit, texts, holding: (input, id), event) } catch {
            released([id])
            throw error
        }
    }

    private func startTimer(_ id: HoldID) {
        let end = clock.now + Self.pressLimit
        let timer = Task { [clock, weak self] in
            guard (try? await clock.sleep(until: end)) != nil else { return }
            self?.cut(.overdue)
        }
        state.withLock { $0.timers[id] = timer }
    }

    /// Lets go of it. This needs no permission, and does nothing if it was let go already.
    public func letGo(_ input: HeldInput) {
        // It is let go in any case, but what is dropped in another window is no success.
        let place = state.withLock { $0.held.last { $0.input == input }?.place }
        if let place = place ?? hands.cursor, !target.isOnTop(window, at: place) { cut(.moved) }
        // If an event hangs, the end of the gesture lets go.
        guard turn.wait(timeout: .now() + releaseLimit) == .success else { return }
        defer { turn.signal() }
        let held = state.withLock { state in
            state.held.lastIndex { $0.input == input }.map { state.held.remove(at: $0) }
        }
        guard let held else { return }
        letGo(held)
        released([held.id])
    }

    /// Where it was pressed, because the hand of the person can have moved the pointer since.
    private func letGo(_ held: Held) {
        guard !person.holds(held.input) else { return }
        if let place = held.place, let cursor = hands.cursor, !Self.isSame(place, cursor), !personHoldsAButton {
            _ = hands.returnCursor(to: place)
        }
        hands.letGo(held.input)
    }

    /// With a button of the person down, a jump of the pointer would become a drag with their next movement.
    private var personHoldsAButton: Bool { (0..<UInt32(32)).contains { person.holds(.button($0)) } }

    /// Less than any app takes for the beginning of a drag.
    private static func isSame(_ one: CGPoint, _ other: CGPoint) -> Bool { abs(one.x - other.x) <= 1 && abs(one.y - other.y) <= 1 }

    func watch(with watch: any PersonWatch) { state.withLock { $0.watch = watch } }

    /// False when the gesture has ended already or the focus cannot be kept apart.
    func take(_ focus: any TakeoverFocus) -> Bool {
        state.withLock { state in
            guard state.cause == nil, focus.beginTakeover() else { return false }
            state.focus = focus
            return true
        }
    }

    var isOver: Bool { state.withLock { $0.cause != nil } }

    /// Called by the event tap, so it leaves the rest to another thread.
    func cut(_ cause: Cause) {
        guard close(cause) else { return }
        hurry()
        queue.async { [self] in release() }
    }

    /// Called by the thread that stops, so it waits for nothing. The key of the stop shortcut is input of the
    /// person, so the gesture may have ended already.
    func stop() {
        let isFirst = close(.released)
        hurry()
        if isFirst { queue.async { [self] in release() } }
    }

    private func hurry() {
        for id in state.withLock({ $0.known }) { holds.letGoSoon(id, within: Self.hurry) }
    }

    private func released(_ ids: [HoldID]) {
        let timers = state.withLock { state in
            state.known.subtract(ids)
            return ids.compactMap { state.timers.removeValue(forKey: $0) }
        }
        for timer in timers { timer.cancel() }
        for id in ids { holds.didRelease(id) }
    }

    /// Lets go of everything and returns the cursor, if that did not happen yet. It waits only for a short time.
    func end(_ cause: Cause) -> Ending {
        _ = close(cause == .finished && !holds.isAvailable ? .unguarded : cause)
        hurry()
        let isDone = DispatchSemaphore(value: 0)
        queue.async { [self] in
            release()
            isDone.signal()
        }
        _ = isDone.wait(timeout: .now() + releaseLimit)
        return state.withLock { $0.ending ?? Ending(cause: $0.cause ?? cause, posted: $0.posted) }
    }

    private func close(_ cause: Cause) -> Bool {
        state.withLock { state in
            guard state.cause == nil else { return false }
            state.cause = cause
            return true
        }
    }

    /// Only on `queue`, after `close`.
    private func release() {
        let (isDone, focus) = state.withLock { ($0.ending != nil, $0.focus) }
        if isDone { return }
        // Before anything that can hang, because from now on the person moves the focus.
        let focusStayed = focus?.endTakeover() ?? true
        turn.wait()
        defer { turn.signal() }
        let (held, posted, cause) = state.withLock { state in
            defer { state.held = [] }
            return (state.held, state.posted, state.cause ?? .released)
        }
        for hold in held.reversed() { letGo(hold) }
        let cursorReturned = posted == 0 || !personHoldsAButton && hands.returnCursor(to: start)
        released(held.map(\.id))
        state.withLock {
            $0.ending = Ending(cause: cause, posted: posted, focusStayed: focusStayed, cursorReturned: cursorReturned, isComplete: true)
        }
    }

    private func deliver(
        _ permit: borrowing ActionPermit, _ texts: TextsLook, holding: (input: HeldInput, id: HoldID)?, _ event: CGEvent
    ) throws(ActionError) {
        guard event.isFromPrivateSource else { throw .notDispatched(.unsupported) }
        if event.movesPointer, let place = state.withLock({ $0.held.first { $0.place != nil }?.place }) {
            guard Self.isSame(place, event.location) else { throw .notDispatched(.unsupported) }
        }
        let isSeen = state.withLock { $0.watch?.isSeeing ?? false } && !person.isSecureInputOn
        if !isSeen { cut(.unseen) }
        if !holds.isAvailable { cut(.unguarded) }
        // On its way to the window the pointer crosses others, which is harmless while nothing is held.
        let isOnItsWay = event.type == .mouseMoved && state.withLock { $0.held.isEmpty }
        if !isOnItsWay, !target.isOnTop(window, at: event.location) { cut(.moved) }
        guard !isOver else { throw .stopped }
        // Without any lock, because the engine asks the backend from inside this call.
        try permit.authorize(texts: texts)
        guard turn.wait(timeout: .now() + releaseLimit) == .success else { throw .stopped }
        defer { turn.signal() }
        let stop = permit.stopCheck
        // Whoever ends it from here on waits for this turn, and lets go of what this event presses.
        let isOpen = state.withLock { state in
            // A stop can have come since the engine was asked.
            guard state.cause == nil, !stop.isStopped else { return false }
            state.posted += 1
            if let holding {
                let isButton = if case .button = holding.input { true } else { false }
                state.held.append(Held(input: holding.input, id: holding.id, place: isButton ? event.location : nil))
                state.known.insert(holding.id)
            }
            return true
        }
        guard isOpen else { throw .stopped }
        hands.post(event)
    }
}
