import AppKit
import IOKit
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
        observe: { SystemSessionObserver($0) }, stopCause: {
            stopCause(session: CGSessionCopyCurrentDictionary() as? [String: Any], consoleLocked: consoleLocked())
        },
        timeAsleep: {
            // The first goes on while the Mac sleeps, the second does not.
            let all = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW), awake = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            return .nanoseconds(Int64(all) - Int64(awake))
        }
    )

    /// `session` is documented for whether this session is the one at the screen. Apple documents nothing
    /// that tells whether the screen is locked. The key in `session` is there only while it is, so its
    /// absence proves nothing; `consoleLocked` says no while it is not. Without that no, nobody may act.
    static func stopCause(session: [String: Any]?, consoleLocked: Any?) -> StopCause? {
        guard let session, session[kCGSessionOnConsoleKey as String] as? Bool == true else { return .otherUser }
        let key = session["CGSSessionScreenIsLocked"]
        if truth(consoleLocked) == true || key as? Bool == true { return .screenLocked }
        return truth(consoleLocked) == false && (key == nil || key as? Bool == false) ? nil : .screenLockUnknown
    }

    /// Nil for anything but a yes or no, also for a number.
    private static func truth(_ value: Any?) -> Bool? {
        guard let value, CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return nil }
        return value as? Bool
    }

    private static func consoleLocked() -> Any? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "IOConsoleLocked" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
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
