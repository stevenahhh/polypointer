import Foundation
import OverlayUI
import SeatCore
import SeatEngine
import Synchronization

/// The app's hold on the engine until the process is gone. Nothing here needs the main thread, which
/// can be busy or stuck when it matters most.
final class EngineControl: SeatControl {
    /// Blocks the thread until the signal or for this long. Returns whether the signal came.
    typealias Wait = @Sendable (DispatchSemaphore, Duration) -> Bool

    /// Longer than an orderly shutdown takes at worst: releasing input and telling every agent its
    /// receipts, each within its own limit. Like the limits of the agents it counts awake time only.
    static let endLimit = Duration.seconds(10)
    /// For each of the two attempts to release input after that, and before sleep. The engine gives a release 2 s.
    static let releaseLimit = Duration.seconds(3)

    private let host: SeatHost
    private let session: Session
    private let wait: Wait
    private let endProcess: @Sendable () -> Void
    private let ending = Mutex(false)

    init(host: SeatHost, session: Session, wait: @escaping Wait, endProcess: @escaping @Sendable () -> Void) {
        self.host = host
        self.session = session
        self.wait = wait
        self.endProcess = endProcess
    }

    var isEnding: Bool { ending.withLock { $0 } }

    func cursorEvents() -> AsyncStream<CursorUpdate> { host.cursorEvents() }
    func snapshot() async -> EngineSnapshot { await host.snapshot() }
    func beginStop(for cause: StopCause) -> Task<Void, Never> { host.beginStop(for: cause) }
    func unseenStop(since epoch: UInt64) -> StopCause? { host.unseenStop(since: epoch) }

    /// Once the app ends, nothing brings the engine back.
    func resume(since epoch: UInt64) async {
        guard !isEnding else { return }
        session.personResumes()
        await host.resume(since: epoch)
        if isEnding { await host.stopAll() }
        // The menu would say that agents may act until one tries.
        if let cause = session.stopCause() { await host.stopAll(for: cause) }
    }

    /// The first step of every way to quit. No event is allowed any more when it returns, also while the
    /// engine is stuck. It waits for nothing and works on any thread. If the process is still there after `endLimit`, it releases what is held and ends it. That
    /// runs on a thread of its own: tasks need the engine or a free thread, which may be what hangs.
    func beginEnd() {
        let isFirst = ending.withLock { ending in
            defer { ending = true }
            return !ending
        }
        guard isFirst else { return }
        host.beginStop(for: .humanStop)
        Thread.detachNewThread { [self] in
            _ = wait(DispatchSemaphore(value: 0), Self.endLimit)
            if !finishes({ [self] in await closeSeats() }) { _ = finishes { [host] in await host.releaseAtOnce() } }
            endProcess()
        }
    }

    private func finishes(_ release: @escaping @Sendable () async -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await release()
            done.signal()
        }
        return wait(done, Self.releaseLimit)
    }

    /// Before the Mac sleeps. Returns when a stop has arrived and no action holds input any more, or when
    /// the engine took longer than it gives a release.
    func waitForRelease() { _ = finishes { [self] in await stopAndReleaseEnded() } }

    private func stopAndReleaseEnded() async {
        let events = host.cursorEvents()
        guard await !isAtRest() else { return }
        for await _ in events where await isAtRest() { return }
    }

    private func isAtRest() async -> Bool {
        let now = await host.snapshot()
        return now.isStopped && now.seats.allSatisfy { $0.runningAction == nil }
    }

    /// Closing a seat releases its input, within the engine's own limit.
    private func closeSeats() async {
        let seats = await host.snapshot().seats
        await withTaskGroup(of: Void.self) { group in
            for seat in seats { group.addTask { [host] in await host.engine.closeSeat(seat.id) } }
        }
    }
}
