/// The human's stop and resume. A stop always wins: it is sent at once, and sent again after a
/// resume that was already under way, so the two cannot take effect in the wrong order.
@MainActor
final class StopControl {
    private let stopAll: @Sendable () async -> Void
    private let resumeAll: @Sendable () async -> Void
    private var stops = 0
    private var resuming: Task<Void, Never>?

    init(stopAll: @escaping @Sendable () async -> Void, resumeAll: @escaping @Sendable () async -> Void) {
        self.stopAll = stopAll
        self.resumeAll = resumeAll
    }

    @discardableResult
    func stop() -> Task<Void, Never> {
        stops += 1
        let resuming = resuming
        return Task { [stopAll] in
            await stopAll()
            guard let resuming else { return }
            await resuming.value
            await stopAll()
        }
    }

    @discardableResult
    func resume() -> Task<Void, Never> {
        let before = stops
        let task = Task {
            guard stops == before else { return }
            await resumeAll()
        }
        resuming = task
        return task
    }
}
