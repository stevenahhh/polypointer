import Foundation
import Synchronization

/// Runs `body` on a thread of its own. The caller goes on only afterwards, so the main thread is left alone meanwhile. The
/// product looks for the press of its shortcut each time that thread is about to rest, so waking it would help the product.
enum QuietThread {
    static func run<Result: Sendable>(_ body: @escaping @Sendable () -> Result) async -> Result {
        await withCheckedContinuation { continuation in
            let thread = Thread { continuation.resume(returning: body()) }
            thread.name = "QuietThread"
            thread.qualityOfService = .userInteractive
            thread.start()
        }
    }

    /// The moment at which `happened` was first true, in seconds since startup, or nil at `deadline`. It is asked every
    /// millisecond on the thread of the caller.
    static func first(until deadline: Double, _ happened: () -> Bool) -> Double? {
        while true {
            let isTrue = happened(), now = ProcessInfo.processInfo.systemUptime
            if isTrue || now > deadline { return isTrue ? now : nil }
            usleep(1000)
        }
    }
}

/// A press into a main thread at rest, and the wait for what follows, without waking that thread.
struct RestedPress: Sendable {
    /// Since when the main thread had been waiting at the press. Nil when it did not come to rest.
    var restingSince: Double?
    var pressed: Double?
    var stopped: Double?
    /// False when the press was held back because it could have gone to another application.
    var mayPost = true
    /// The longest wait that was seen before the press.
    var longestRest = 0.0

    /// Presses at `earliest` or later, once the thread has been waiting for `rest`; gives up at `latest`.
    static func run(
        rest: Double, earliest: Double, latest: Double, stopWithin: Double, waitingSince: @escaping @Sendable () -> Double?,
        mayPost: @escaping @Sendable () -> Bool, post: @escaping @Sendable () -> Void, hasStopped: @escaping @Sendable () -> Bool
    ) async -> RestedPress {
        await QuietThread.run {
            var result = RestedPress()
            func rests() -> Double? {
                guard let since = waitingSince() else { return nil }
                let time = ProcessInfo.processInfo.systemUptime
                result.longestRest = max(result.longestRest, time - since)
                return time >= earliest && time - since >= rest ? since : nil
            }
            _ = QuietThread.first(until: latest) {
                guard rests() != nil else { return false }
                result.mayPost = mayPost()
                // Asking took time.
                guard result.mayPost, let since = rests() else { return !result.mayPost }
                (result.restingSince, result.pressed) = (since, ProcessInfo.processInfo.systemUptime)
                post()
                return true
            }
            if let pressed = result.pressed { result.stopped = QuietThread.first(until: pressed + stopWithin, hasStopped) }
            return result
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
