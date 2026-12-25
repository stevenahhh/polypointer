import CoreGraphics
import Dispatch
import SeatCore
import Synchronization
import SystemKit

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
///
/// It drags nothing. After a swipe to another Space or in Mission Control the release would drop what is dragged
/// into whatever is under the pointer, and nothing public prevents that safely: Escape ends only some drags and goes
/// to the window with the keyboard, which is the person's by then, and the place where the drag began is
/// covered too. So a button stays where it was pressed until it is let go.
public final class PointerTakeover: Sendable {
    static let answerTimeout = Duration.seconds(1)
    /// When the app is dead, macOS no longer counts its child as a part of it, and whether the watchdog may then
    /// still post is not known. True only after a screen run of `ProbeDriver guard` has shown it.
    private static let isReleaseAfterDeathShown = false

    private let hands: any PointerHands
    private let person: any PersonInput
    private let monitor: any PersonMonitor
    private let holds: any HoldReporting
    private let focus: any TakeoverFocus
    private let target: any PointerTarget
    private let clock: any EngineClock
    private let releaseLimit: DispatchTimeInterval
    private let isReleaseAfterDeathShown: Bool
    /// There is one cursor, so there is one gesture at a time.
    private let current = Mutex<PointerGesture?>(nil)

    /// `tag` marks the events of this app.
    public convenience init(tag: Int64, holds: any HoldReporting, focus: any TakeoverFocus, clock: any EngineClock) {
        self.init(
            hands: SystemPointerHands(tag: tag), person: SystemPersonInput(), monitor: TapPersonMonitor(tag: tag), holds: holds,
            focus: focus, target: SystemPointerTarget(), clock: clock, releaseLimit: .milliseconds(100),
            isReleaseAfterDeathShown: Self.isReleaseAfterDeathShown
        )
    }

    init(
        hands: any PointerHands, person: any PersonInput, monitor: any PersonMonitor, holds: any HoldReporting,
        focus: any TakeoverFocus, target: any PointerTarget, clock: any EngineClock, releaseLimit: DispatchTimeInterval,
        isReleaseAfterDeathShown: Bool
    ) {
        (self.hands, self.person, self.monitor) = (hands, person, monitor)
        (self.holds, self.focus, self.target) = (holds, focus, target)
        (self.clock, self.releaseLimit) = (clock, releaseLimit)
        self.isReleaseAfterDeathShown = isReleaseAfterDeathShown
    }

    /// Whether to offer it at all. It waits for nothing.
    public var isAvailable: Bool { unavailability == nil }

    /// Why it is not offered.
    public var unavailability: String? {
        if !isReleaseAfterDeathShown { return "no screen run has shown yet that a held button is let go when the app is dead" }
        return holds.isAvailable ? nil : "the watchdog does not run"
    }

    /// Runs `body` once, which posts only through the gesture. The report goes into the `Delivery`.
    public func run<T: Sendable>(
        _ permit: borrowing ActionPermit,
        _ body: @Sendable (PointerGesture, borrowing ActionPermit) async throws(ActionError) -> T
    ) async throws(ActionError) -> (T, HumanGuard.Report) {
        guard permit.guardPlan == .takeOverPointer, isAvailable else { throw .notDispatched(.unsupported) }
        guard let start = hands.cursor else { throw .notDispatched(.humanPresent) }
        let gesture = PointerGesture(
            seat: permit.seat, window: permit.window, start: start, hands: hands, person: person, holds: holds, target: target,
            clock: clock, releaseLimit: releaseLimit
        )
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
        let spaceWatch = target.watchSpace { gesture.cut(.moved) }
        defer { spaceWatch.stop() }
        // It does not wait for the engine, which may be stuck.
        let stopWatch = permit.stopCheck.whenStopped { gesture.stop() }
        defer { stopWatch.end() }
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
        case .person, .unseen, .unguarded, .moved, .overdue:
            let (reason, why): (NotDispatchedReason, String) = switch ending.cause {
            case .person: (.humanPresent, "the person used the mouse or the keyboard")
            case .moved: (.surroundingsChanged, "another window came under the pointer")
            case .unguarded: (.unsupported, "nobody would have let go after a crash")
            case .overdue: (.unsupported, "a button was down for too long")
            default: (.humanPresent, "input of the person could not be seen")
            }
            guard ending.posted > 0 else { throw .notDispatched(reason) }
            throw .dispatchedUnverified(Observation("stopped, because \(why)"))
        case .finished:
            guard ending.isComplete else { throw .dispatchedUnverified(Observation("an event hangs, so nothing is known about its end")) }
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

    /// For `InputBackend.releaseAll`. Returns after everything was let go and the cursor is back, or after a
    /// short time when an event hangs.
    public func releaseAll(seat: SeatID) {
        guard let gesture = current.withLock({ $0 }), gesture.seat == seat else { return }
        _ = gesture.end(.released)
    }
}
