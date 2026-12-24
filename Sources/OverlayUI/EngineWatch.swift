import SeatCore
import SeatEngine
import Synchronization

/// What the overlay needs from the engine. The app passes its `SeatHost`.
public protocol SeatControl: CursorStream {
    /// No action may do anything any more when it returns. It waits for nothing. Every call raises the
    /// `stopEpoch` of later snapshots by exactly one. The task ends when the engine has stopped.
    @discardableResult
    func beginStop(for cause: StopCause) -> Task<Void, Never>
    /// Why agents were stopped last, if a snapshot with this `stopEpoch` does not show it yet. Answers at once.
    func unseenStop(since epoch: UInt64) -> StopCause?
    /// Does nothing when anybody stopped after `epoch`.
    func resume(since epoch: UInt64) async
    func snapshot() async -> EngineSnapshot
}

extension SeatHost: SeatControl {
    public func cursorEvents() -> AsyncStream<CursorUpdate> { engine.cursorEvents() }
}

/// Decides which changes ask for a snapshot at once and which wait for the end of the pause.
struct SnapshotPace {
    private var isPaused = false
    /// A change arrived during the pause.
    private var missed = false
    private var round: UInt64 = 0

    /// Whether to ask now.
    mutating func change() -> Bool {
        if isPaused { missed = true }
        return !isPaused
    }

    mutating func begin() -> UInt64 {
        isPaused = true
        missed = false
        round += 1
        return round
    }

    /// Whether to ask now. The end of an older round does not end a newer one.
    mutating func end(_ round: UInt64) -> Bool {
        guard self.round == round else { return false }
        isPaused = false
        defer { missed = false }
        return missed
    }
}

/// Follows the engine. The state is always a snapshot; an event only says that there is a newer
/// one. The stream loses its oldest events when its reader is slow, so an event follows every loss
/// and corrects it. Snapshots are taken one after another, so an older one never replaces a newer.
///
/// A snapshot is taken at the start and after:
/// - every event. Input that gets stuck is always followed by one: the action's receipt, or
///   `inputStuck` when its window leaves the seat;
/// - every stop and resume from the overlay, every beginning and end of a confirmation request,
///   every opening of the menu and every `SeatOverlay.refresh()`.
///
/// Only one change can stay unseen for longer: stuck input that ends without an event. The menu
/// shows it as soon as it is opened.
///
/// After a snapshot, events wait for `pause` and then share the next one. Stops, resumes and
/// `refresh` do not wait. The timer of the pause runs once, so nothing runs at rest.
final class EngineWatch: Sendable {
    static let pause = Duration.milliseconds(50)

    private struct Pace {
        var snapshots = SnapshotPace()
        var timer: Task<Void, Never>?
        var liveTimers = 0
        var tasks: [Task<Void, Never>] = []
    }

    private let control: any SeatControl
    private let clock: any EngineClock
    private let traces = Mutex(SeatTraces())
    private let pace = Mutex(Pace())
    private let changes: AsyncStream<Void>
    private let changed: AsyncStream<Void>.Continuation

    init(control: any SeatControl, clock: any EngineClock) {
        self.control = control
        self.clock = clock
        (changes, changed) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Timers that have not ended yet, cancelled ones included.
    var liveTimers: Int { pace.withLock { $0.liveTimers } }

    /// Asks for a new snapshot without waiting for the pause. For what the human or the app does.
    func refresh() { changed.yield() }

    /// Subscribes before it returns, so no later event is missed. Call once.
    func start(onState: @escaping @MainActor @Sendable (SeatBoard) -> Void) {
        let updates = control.cursorEvents()
        // Off the main actor, where a busy app cannot make this reader slow.
        let reader = Task.detached(priority: .userInitiated) { [self] in
            for await update in updates {
                traces.withLock { $0.apply(update) }
                switch update.event {
                case .stopped, .resumed: refresh()
                default: refreshSoon()
                }
            }
        }
        let asker = Task.detached(priority: .userInitiated) { [self] in
            for await _ in changes {
                beginPause()
                let snapshot = await control.snapshot()
                let board = SeatBoard(snapshot: snapshot, traces: traces.withLock { $0 })
                guard !Task.isCancelled else { return }
                await onState(board)
            }
        }
        pace.withLock { $0.tasks = [reader, asker] }
        refresh()
    }

    func stop() {
        pace.withLock { pace in
            for task in pace.tasks { task.cancel() }
            pace.tasks = []
            pace.timer?.cancel()
        }
    }

    /// Asks for a new snapshot at once, or when the pause ends. For everything agents can cause.
    func refreshSoon() {
        if pace.withLock({ $0.snapshots.change() }) { refresh() }
    }

    /// Called before the snapshot is asked for: it covers every event so far, and a later one
    /// asks again when the pause ends.
    private func beginPause() {
        let deadline = clock.now + Self.pause
        pace.withLock { pace in
            pace.timer?.cancel()
            pace.liveTimers += 1
            let round = pace.snapshots.begin()
            pace.timer = Task.detached(priority: .userInitiated) { [self] in
                try? await clock.sleep(until: deadline)
                endPause(round)
            }
        }
    }

    private func endPause(_ round: UInt64) {
        let missed = pace.withLock { pace in
            pace.liveTimers -= 1
            return pace.snapshots.end(round)
        }
        if missed { refresh() }
    }
}
