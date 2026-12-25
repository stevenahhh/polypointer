import Foundation
import Synchronization

/// Waits without the main thread. The product looks for the press of its shortcut each time that thread is about to rest,
/// so a wait that wakes it would help the product. The app itself wakes it every 0.5 s.
enum QuietWait {
    /// The moment at which `happened` was first true, in seconds since startup, or nil at `deadline`. It is asked every
    /// millisecond on a thread of its own. The caller goes on only afterwards.
    static func first(until deadline: Double, _ happened: @escaping @Sendable () -> Bool) async -> Double? {
        await withCheckedContinuation { continuation in
            let thread = Thread {
                while true {
                    let isTrue = happened(), now = ProcessInfo.processInfo.systemUptime
                    if isTrue || now > deadline { return continuation.resume(returning: isTrue ? now : nil) }
                    usleep(1000)
                }
            }
            thread.name = "QuietWait"
            thread.qualityOfService = .userInteractive
            thread.start()
        }
    }
}

/// Sees when the main thread waits in its loop and when it wakes up, whoever woke it. It wakes nothing itself, and can be
/// asked on any thread.
@MainActor
final class WakeCounter {
    private struct State {
        var moments: [Double] = []
        /// Nil while the thread does something.
        var waitingSince: Double?
    }
    private nonisolated let state = Mutex(State())
    private var observer: CFRunLoopObserver?

    nonisolated var moments: [Double] { state.withLock { $0.moments } }
    nonisolated var waitingSince: Double? { state.withLock { $0.waitingSince } }

    init() {
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue
        // Last, so that the work of every other observer is done when the wait begins.
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, CFIndex.max) { [weak self] _, activity in
            let now = ProcessInfo.processInfo.systemUptime
            self?.state.withLock { state in
                state.waitingSince = activity == .beforeWaiting ? now : nil
                if activity == .afterWaiting { state.moments.append(now) }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func count(from start: Double, to end: Double) -> Int { moments.count { $0 >= start && $0 <= end } }

    /// Whether the thread has been waiting without a break for so long. A busy one does not rest.
    nonisolated func hasRested(for quiet: Double) -> Bool {
        waitingSince.map { ProcessInfo.processInfo.systemUptime - $0 >= quiet } ?? false
    }

    func end() {
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
    }
}
