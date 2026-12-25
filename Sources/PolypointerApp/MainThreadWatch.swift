import Foundation
import Synchronization

/// Notices that the main thread does not answer. The person can then neither press the stop shortcut nor click
/// in the menu. It has a thread of its own, because the threads for tasks can all be taken.
final class MainThreadWatch: Sendable {
    /// Between an answer and the next question.
    static let rest = Duration.milliseconds(500)
    static let pause = Duration.milliseconds(100)
    /// So many pauses in a row without an answer are a hang. They are counted and not timed: while the Mac sleeps or
    /// a debugger holds the process, this thread does not run either, and all of that is one pause.
    static let patience = 10

    private let ask: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let wait: EngineControl.Wait
    private let onHang: @Sendable () -> Void
    private let isEnded = Atomic(false)
    private let ended = DispatchSemaphore(value: 0)
    private let activity: Activity
    private let held = Mutex<(any NSObjectProtocol)?>(nil)

    /// What keeps App Nap from slowing the watch down: it would notice a hang only after 2 to 3 s instead of 1 s.
    struct Activity: Sendable {
        let begin: @Sendable () -> any NSObjectProtocol
        let end: @Sendable (any NSObjectProtocol) -> Void

        static let system = Activity(
            begin: {
                ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "watching the main thread while agents are connected")
            },
            end: { ProcessInfo.processInfo.endActivity($0) })
    }

    /// `onHang` runs once for each hang, on the thread of the watch.
    init(
        ask: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = MainThreadWatch.askRunLoop,
        wait: @escaping EngineControl.Wait, activity: Activity = .system, onHang: @escaping @Sendable () -> Void
    ) {
        self.ask = ask
        self.activity = activity
        self.wait = wait
        self.onHang = onHang
    }

    func start() {
        let thread = Thread { [self] in while !isEnded.load(ordering: .acquiring) { askOnce() } }
        // Agents must not be able to keep it from running.
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func end() {
        isEnded.store(true, ordering: .releasing)
        ended.signal()
        agents(areConnected: false)
    }

    /// App Nap stays away from the watch only while agents are connected: without them nobody acts, and nothing needs a stop.
    func agents(areConnected: Bool) {
        let old: (any NSObjectProtocol)? = held.withLock { held in
            guard areConnected != (held != nil) else { return nil }
            let old = held
            held = areConnected ? activity.begin() : nil
            return old
        }
        if let old { activity.end(old) }
    }

    func askOnce() {
        let answer = DispatchSemaphore(value: 0)
        ask { answer.signal() }
        var missed = 0
        while !wait(answer, Self.pause) {
            guard !isEnded.load(ordering: .acquiring) else { return }
            missed += 1
            if missed == Self.patience { onHang() }
        }
        _ = wait(ended, Self.rest)
    }

    /// Keys and clicks come through the run loop too, also while a menu is open. A block of the main queue would
    /// wait for the end of the one in which something else runs the loop.
    static func askRunLoop(_ answer: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue, answer)
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}
