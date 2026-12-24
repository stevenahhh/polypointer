/// The one path for the human's stop and resume, in the order in which they were decided.
///
/// A stop is sent at once and waits for nothing. A resume waits until everything decided before
/// it has finished and is dropped when a stop was decided after it. A stop that finds a resume
/// already sent is sent again after it, so the engine cannot end up resumed.
@MainActor
final class StopControl {
    /// How many stops had been decided at some moment.
    struct Mark: Equatable { fileprivate let stops: Int }

    private let stopAll: @Sendable () async -> Void
    private let resumeAll: @Sendable () async -> Void
    private var stops = 0
    private var openResumes = 0
    private var last: Task<Void, Never>?

    init(stopAll: @escaping @Sendable () async -> Void, resumeAll: @escaping @Sendable () async -> Void) {
        self.stopAll = stopAll
        self.resumeAll = resumeAll
    }

    /// Taken before the human is asked, so a stop at any later moment outranks the answer.
    var mark: Mark { Mark(stops: stops) }

    @discardableResult
    func stop() -> Task<Void, Never> {
        stops += 1
        let earlier = last
        let overtakesResume = openResumes > 0
        let task = Task { [stopAll] in
            await stopAll()
            await earlier?.value
            if overtakesResume { await stopAll() }
        }
        last = task
        return task
    }

    /// The engine was stopped by someone else; resumes decided before that no longer count.
    func noteStop() { stops += 1 }

    @discardableResult
    func resume(decidedAfter mark: Mark) -> Task<Void, Never> {
        let earlier = last
        openResumes += 1
        let task = Task {
            defer { openResumes -= 1 }
            await earlier?.value
            guard self.mark == mark else { return }
            await resumeAll()
        }
        last = task
        return task
    }
}
