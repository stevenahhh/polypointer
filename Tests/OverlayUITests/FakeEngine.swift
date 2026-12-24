import SeatCore
import Synchronization
@testable import OverlayUI

/// The engine's state as its events describe it.
struct EngineTruth: Sendable {
    private var position: UInt64 = 0
    private var isStopped = false
    private var stopCause: StopCause?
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
        case .stopped(let epoch): (isStopped, stopEpoch, stopCause) = (true, epoch, stopCause ?? .humanStop)
        case .resumed: (isStopped, stopCause) = (false, nil)
        case .inputStuck(let window, let unreleased): stuck[window] = unreleased
        case .vacated: break
        }
        return CursorUpdate(position: position, event: event)
    }

    mutating func stop(for cause: StopCause) {
        stopCause = stopCause ?? cause
        _ = apply(.stopped(epoch: stopEpoch + 1))
    }

    var snapshot: EngineSnapshot {
        EngineSnapshot(
            position: position, isStopped: isStopped, stopCause: stopCause, stopEpoch: stopEpoch,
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

    func beginStop(for cause: StopCause) -> Task<Void, Never> {
        state.withLock {
            $0.calls.append("stop")
            $0.truth.stop(for: cause)
        }
        stopped.add()
        return Task {}
    }

    func unseenStop(since epoch: UInt64) -> StopCause? {
        let truth = truth
        return truth.stopEpoch > epoch ? truth.stopCause : nil
    }

    func resume(since epoch: UInt64) async {
        let isAllowed = state.withLock {
            guard $0.truth.snapshot.stopEpoch == epoch else { return false }
            $0.calls.append("resume")
            _ = $0.truth.apply(.resumed)
            return true
        }
        if isAllowed { resumed.add() }
    }

    func snapshot() async -> EngineSnapshot {
        asked.add()
        return truth
    }

    func cursorEvents() -> AsyncStream<CursorUpdate> { updates }
}
