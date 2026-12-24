import SeatCore

/// The one path for the human's stop and resume, in the order in which they were decided.
///
/// A stop is in force when `stop` returns, on the thread of the caller, and waits for nothing. A resume waits
/// until everything decided before it has finished, and is dropped when a stop was decided after it, here or
/// elsewhere. One that was sent already names the stops it knew of, and the engine refuses it after any other.
///
/// The engine counts every stop. Those beyond the ones sent here are foreign.
@MainActor
final class StopControl {
    /// How many stops had been decided at some moment.
    struct Mark: Equatable { fileprivate let stops: Int }

    private let stopEpoch: @Sendable () async -> UInt64
    private let beginStop: @Sendable (StopCause) -> Task<Void, Never>
    private let resumeAll: @Sendable (_ epoch: UInt64) async -> Void
    private var stops = 0
    private var sent: UInt64 = 0
    private var foreign: UInt64 = 0
    private var last: Task<Void, Never>?

    init(
        stopEpoch: @escaping @Sendable () async -> UInt64, beginStop: @escaping @Sendable (StopCause) -> Task<Void, Never>,
        resumeAll: @escaping @Sendable (_ epoch: UInt64) async -> Void
    ) {
        self.stopEpoch = stopEpoch
        self.beginStop = beginStop
        self.resumeAll = resumeAll
    }

    /// Taken before the human is asked, so a stop at any later moment outranks the answer.
    var mark: Mark { Mark(stops: stops) }

    @discardableResult
    func stop(for cause: StopCause = .humanStop) -> Task<Void, Never> {
        let first = send(for: cause)
        stops += 1
        let earlier = last
        let task = Task {
            await first.value
            await earlier?.value
        }
        last = task
        return task
    }

    /// True when the engine's count shows a foreign stop that was not noted yet. It then counts as
    /// decided now, and resumes decided before it no longer do.
    func noteStops(epoch: UInt64) -> Bool {
        guard foreignStops(in: epoch) > foreign else { return false }
        foreign = foreignStops(in: epoch)
        stops += 1
        return true
    }

    @discardableResult
    func resume(decidedAfter mark: Mark) -> Task<Void, Never> {
        let earlier = last
        let task = Task {
            await earlier?.value
            guard self.mark == mark else { return }
            let epoch = await stopEpoch()
            guard self.mark == mark, foreignStops(in: epoch) <= foreign else { return }
            await resumeAll(epoch)
        }
        last = task
        return task
    }

    private func send(for cause: StopCause) -> Task<Void, Never> {
        sent += 1
        return beginStop(cause)
    }

    /// At least this many; a snapshot from before the last stop from here lowers it.
    private func foreignStops(in epoch: UInt64) -> UInt64 { epoch > sent ? epoch - sent : 0 }
}
