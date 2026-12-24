import OverlayUI
import SeatCore
import SeatEngine
import Synchronization

/// The app's hold on the engine until the process is gone. Nothing here needs the main thread, which
/// can be busy or stuck when it matters most.
final class EngineControl: SeatControl {
    /// Longer than an orderly shutdown takes at worst: releasing input and telling every agent its
    /// receipts, each within its own limit.
    static let endLimit = Duration.seconds(10)

    private let host: SeatHost
    private let clock: any EngineClock
    private let endProcess: @Sendable () -> Void
    private let ending = Mutex(false)

    init(host: SeatHost, clock: any EngineClock, endProcess: @escaping @Sendable () -> Void) {
        self.host = host
        self.clock = clock
        self.endProcess = endProcess
    }

    var isEnding: Bool { ending.withLock { $0 } }

    func cursorEvents() -> AsyncStream<CursorUpdate> { host.cursorEvents() }
    func snapshot() async -> EngineSnapshot { await host.snapshot() }
    func stopAll(for cause: StopCause) async { await host.stopAll(for: cause) }

    /// Once the app ends, nothing brings the engine back.
    func resume() async {
        guard !isEnding else { return }
        await host.resume()
        if isEnding { await host.stopAll() }
    }

    /// The first step of every way to quit. It stops the engine, waits for nothing and works on any
    /// thread. If the process is still there after `endLimit`, it releases what is held and ends it.
    func beginEnd() {
        let isFirst = ending.withLock { ending in
            defer { ending = true }
            return !ending
        }
        guard isFirst else { return }
        Task.detached(priority: .userInitiated) { [host] in await host.stopAll() }
        Task.detached { [self] in
            try? await clock.sleep(until: clock.now + Self.endLimit)
            await closeSeats()
            endProcess()
        }
    }

    /// Returns when no action holds input any more.
    func stopAndRelease() async {
        let events = host.cursorEvents()
        await host.stopAll()
        guard await isActing() else { return }
        for await _ in events where await !isActing() { return }
    }

    private func isActing() async -> Bool { await host.snapshot().seats.contains { $0.runningAction != nil } }

    /// Closing a seat releases its input, within the engine's own limit.
    private func closeSeats() async {
        let seats = await host.snapshot().seats
        await withTaskGroup(of: Void.self) { group in
            for seat in seats { group.addTask { [host] in await host.engine.closeSeat(seat.id) } }
        }
    }
}
