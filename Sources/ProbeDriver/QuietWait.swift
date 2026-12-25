import Foundation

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

/// Counts how often the main thread woke up, whoever woke it. It wakes nothing itself.
@MainActor
final class WakeCounter {
    private(set) var moments: [Double] = []
    private var observer: CFRunLoopObserver?

    init() {
        observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, 0) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.moments.append(ProcessInfo.processInfo.systemUptime) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func count(from start: Double, to end: Double) -> Int { moments.count { $0 >= start && $0 <= end } }

    func end() {
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
    }
}
