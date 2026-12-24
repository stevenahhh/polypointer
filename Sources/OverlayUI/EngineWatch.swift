import SeatCore
import SeatEngine
import Synchronization

/// What the overlay needs from the engine. The app passes its `SeatHost`.
public protocol SeatControl: CursorStream {
    func stopAll() async
    func resume() async
    var isStopped: Bool { get async }
    func leasedWindow(for seat: SeatID) async -> WindowRef?
}

extension SeatHost: SeatControl {
    public var isStopped: Bool { get async { await engine.isStopped } }
    public func leasedWindow(for seat: SeatID) async -> WindowRef? { await engine.leasedWindow(for: seat) }
    public nonisolated func cursorEvents() -> AsyncStream<CursorEvent> { engine.cursorEvents() }
}

/// Follows the engine. The event stream loses its oldest events when its reader is slow, so it is
/// only a hint: events are read off the main actor, where a busy app cannot hold them up, and
/// after them the engine itself is asked for the stop state and the leases. Questions are asked
/// one after another, so an older answer never replaces a newer one.
///
/// The engine does not list its seats or its stuck windows. A lost event about an idle seat
/// opening or closing, or about stuck input, therefore cannot be made up for here.
final class EngineWatch: Sendable {
    private let control: any SeatControl
    private let board = Mutex(SeatBoard())
    private let changes: AsyncStream<Void>
    private let changed: AsyncStream<Void>.Continuation

    init(control: any SeatControl) {
        self.control = control
        (changes, changed) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Asks the engine again; many calls in a row cause one question.
    func refresh() { changed.yield() }

    /// Subscribes before it returns, so no later event is missed. Call once.
    func start(onState: @escaping @MainActor @Sendable (SeatBoard) -> Void) -> [Task<Void, Never>] {
        let events = control.cursorEvents()
        let reader = Task.detached(priority: .userInitiated) { [self] in
            for await event in events {
                board.withLock { $0.apply(event) }
                refresh()
            }
        }
        let asker = Task.detached(priority: .userInitiated) { [self] in
            for await _ in changes {
                var state = board.withLock { $0 }
                let isStopped = await control.isStopped
                var leases: [SeatID: WindowRef] = [:]
                for seat in state.mentioned { leases[seat] = await control.leasedWindow(for: seat) }
                state.reconcile(isStopped: isStopped, leases: leases)
                guard !Task.isCancelled else { return }
                await onState(state)
            }
        }
        refresh()
        return [reader, asker]
    }
}
