import SeatCore
import SeatEngine
import Synchronization

/// What the overlay needs from the engine. The app passes its `SeatHost`.
public protocol SeatControl: CursorStream {
    func stopAll() async
    func resume() async
    func snapshot() async -> EngineSnapshot
}

extension SeatHost: SeatControl {
    public func cursorEvents() -> AsyncStream<CursorUpdate> { engine.cursorEvents() }
}

/// Follows the engine. The state is always a snapshot; an event only says that there is a newer
/// one. The stream loses its oldest events when its reader is slow, so an event follows every loss
/// and corrects it. Snapshots are taken one after another, so an older one never replaces a newer.
///
/// A snapshot is taken at the start and after:
/// - every event. Input that gets stuck is always followed by one: the action's receipt, or
///   `inputStuck` when its window leaves the seat;
/// - every stop and resume from the overlay, every confirmation request and every opening of the
///   menu.
///
/// Only one change can stay unseen for longer: stuck input that ends without an event. The menu
/// shows it as soon as it is opened. Nothing here waits on a clock, so nothing runs at rest.
final class EngineWatch: Sendable {
    private let control: any SeatControl
    private let traces = Mutex(SeatTraces())
    private let changes: AsyncStream<Void>
    private let changed: AsyncStream<Void>.Continuation

    init(control: any SeatControl) {
        self.control = control
        (changes, changed) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Asks for a new snapshot; many calls in a row cause one.
    func refresh() { changed.yield() }

    /// Subscribes before it returns, so no later event is missed. Call once.
    func start(onState: @escaping @MainActor @Sendable (SeatBoard) -> Void) -> [Task<Void, Never>] {
        let updates = control.cursorEvents()
        // Off the main actor, where a busy app cannot make this reader slow.
        let reader = Task.detached(priority: .userInitiated) { [self] in
            for await update in updates {
                traces.withLock { $0.apply(update) }
                refresh()
            }
        }
        let asker = Task.detached(priority: .userInitiated) { [self] in
            for await _ in changes {
                let snapshot = await control.snapshot()
                let board = SeatBoard(snapshot: snapshot, traces: traces.withLock { $0 })
                guard !Task.isCancelled else { return }
                await onState(board)
            }
        }
        refresh()
        return [reader, asker]
    }
}
