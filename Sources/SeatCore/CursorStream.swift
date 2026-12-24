/// What the overlay needs to draw seats and their cursors.
public enum CursorEvent: Hashable, Sendable {
    case opened(SeatID)
    case closed(SeatID)
    case leased(SeatID, WindowRef?)
    case acting(SeatID, WindowRef, IntentKind, Target?, BackendKind)
    case finished(ActionReceipt)
    case stopped(epoch: UInt64)
}

public protocol CursorStream: Sendable {
    /// A new subscription; it ends when the subscriber stops iterating.
    func cursorEvents() -> AsyncStream<CursorEvent>
}
