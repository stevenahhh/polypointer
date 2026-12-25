/// What the overlay and menu need to draw seats, cursors and the stop state.
public enum CursorEvent: Hashable, Sendable {
    case opened(SeatID)
    case closed(SeatID)
    case leased(SeatID, WindowRef?)
    case acting(SeatID, WindowRef, IntentKind, Target?, BackendKind)
    case finished(ActionReceipt)
    case stopped(epoch: UInt64)
    case resumed
    /// Input in this window was not confirmed released when the window left its seat, or after it closed under an
    /// action. It cannot be leased again until the release returns, which `vacated` tells.
    case inputStuck(WindowRef, unreleased: Set<BackendKind>)
    /// The window left this seat, and every release of the seat's input has returned, however long that took.
    /// Told once for each lease, and never when a release hangs.
    case vacated(SeatID, WindowRef)
}

/// One event and its place among all events of the engine, counted from 1 without gaps. A slow
/// subscriber loses the oldest events, which shows as a gap.
public struct CursorUpdate: Hashable, Sendable {
    public let position: UInt64
    public let event: CursorEvent

    public init(position: UInt64, event: CursorEvent) {
        self.position = position
        self.event = event
    }
}

public protocol CursorStream: Sendable {
    /// A new subscription; it ends when the subscriber stops iterating.
    func cursorEvents() -> AsyncStream<CursorUpdate>
}

/// The state of the engine at one moment.
public struct EngineSnapshot: Hashable, Sendable {
    public struct Seat: Hashable, Sendable {
        public let id: SeatID
        public let lease: WindowRef?
        /// Also set while the action waits for a confirmation or for the release of its input.
        public let runningAction: IntentKind?

        public init(id: SeatID, lease: WindowRef?, runningAction: IntentKind?) {
            self.id = id
            self.lease = lease
            self.runningAction = runningAction
        }
    }

    /// The position of the last event this state includes: an update with a higher position is
    /// newer than the snapshot, every other one is older. Not every change has an event: stuck
    /// input can appear in a leased window, or end, without one.
    public let position: UInt64
    public let isStopped: Bool
    /// Why, since the first stop after the last resume.
    public let stopCause: StopCause?
    /// The number of "stop all" so far. It stays after a resume.
    public let stopEpoch: UInt64
    /// The open seats by slot.
    public let seats: [Seat]
    /// Windows with input that was not confirmed released, leased ones included, and the backends
    /// that may still hold it.
    public let stuckInput: [WindowRef: Set<BackendKind>]
    /// Windows that no seat holds any more and for which `vacated` was not told yet.
    public let leaving: Set<WindowRef>

    public init(
        position: UInt64, isStopped: Bool, stopCause: StopCause? = nil, stopEpoch: UInt64, seats: [Seat],
        stuckInput: [WindowRef: Set<BackendKind>], leaving: Set<WindowRef> = []
    ) {
        self.leaving = leaving
        self.position = position
        self.isStopped = isStopped
        self.stopCause = stopCause
        self.stopEpoch = stopEpoch
        self.seats = seats
        self.stuckInput = stuckInput
    }
}
