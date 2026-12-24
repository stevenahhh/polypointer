/// What the overlay and menu need to draw seats, cursors and the stop state.
public enum CursorEvent: Hashable, Sendable {
    case opened(SeatID)
    case closed(SeatID)
    case leased(SeatID, WindowRef?)
    case acting(SeatID, WindowRef, IntentKind, Target?, BackendKind)
    case finished(ActionReceipt)
    case stopped(epoch: UInt64)
    case resumed
    /// Input in this window could not be confirmed released when its seat closed; the window
    /// cannot be leased again until it closes.
    case inputStuck(WindowRef, unreleased: Set<BackendKind>)
}

public protocol CursorStream: Sendable {
    /// A new subscription; it ends when the subscriber stops iterating.
    func cursorEvents() -> AsyncStream<CursorEvent>
}
