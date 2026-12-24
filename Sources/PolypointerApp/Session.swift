import AppKit
import SeatCore
import Synchronization

/// Whether the person can see what agents do. When not, agents stop, and only the person resumes them.
final class Session: Sendable {
    /// The clocks differ by less when the Mac did not sleep.
    private static let shortestSleep = Duration.seconds(1)

    private let edge: SessionEdge
    /// How long the Mac had slept when the app started or the person last resumed.
    private let knownSleep: Mutex<Duration>

    init(_ edge: SessionEdge) {
        self.edge = edge
        knownSleep = Mutex(edge.timeAsleep())
    }

    /// Why nobody may act now. It also finds a sleep that was never reported, as in a dark wake.
    func stopCause() -> StopCause? {
        if let cause = edge.stopCause() { return cause }
        return edge.timeAsleep() - knownSleep.withLock { $0 } > Self.shortestSleep ? .macSlept : nil
    }

    func personResumes() { knownSleep.withLock { $0 = edge.timeAsleep() } }
}

/// What the system says about the session.
struct SessionEdge: Sendable {
    /// Reports that agents must stop, and why. The Mac goes to sleep only after the handler returned.
    /// Whoever calls it keeps the result.
    var observe: @MainActor (@escaping @MainActor (StopCause) -> Void) -> AnyObject
    var stopCause: @Sendable () -> StopCause?
    /// Since the Mac started.
    var timeAsleep: @Sendable () -> Duration

    static let live = SessionEdge(
        observe: { SystemSessionObserver($0) }, stopCause: { currentStopCause() },
        timeAsleep: {
            // The first goes on while the Mac sleeps, the second does not.
            let all = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW), awake = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            return .nanoseconds(Int64(all) - Int64(awake))
        }
    )

    /// Public API tells whether this session is the one at the screen. For a locked screen there is only a
    /// key that Apple does not document; if it is gone one day, the notification is all that is left.
    private static func currentStopCause() -> StopCause? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true
        else { return .otherUser }
        return session["CGSSessionScreenIsLocked"] as? Bool == true ? .screenLocked : nil
    }
}

@MainActor
private final class SystemSessionObserver: NSObject {
    private let handler: @MainActor (StopCause) -> Void

    init(_ handler: @escaping @MainActor (StopCause) -> Void) {
        self.handler = handler
        super.init()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(userChanged), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        // Not documented by Apple. Without `deliverImmediately` it would wait until this app becomes active,
        // which an app without windows never does.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(screenLocked), name: Notification.Name("com.apple.screenIsLocked"), object: nil,
            suspensionBehavior: .deliverImmediately
        )
    }

    @objc private func willSleep() { handler(.macSlept) }
    @objc private func userChanged() { handler(.otherUser) }
    @objc private func screenLocked() { handler(.screenLocked) }
}
