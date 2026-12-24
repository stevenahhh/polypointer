import AppKit
import IOKit

/// What an event says about its origin. A sender can forge all of it.
struct InputFacts: Equatable, Sendable {
    /// The process that posted the event; 0 for a device, nil when the event has no origin record.
    var sourcePID: Int64?
    var sourceStateID: Int64?
    var userData: Int64?
    /// Seconds since startup.
    var timestamp: TimeInterval

    init(sourcePID: Int64?, sourceStateID: Int64?, userData: Int64?, timestamp: TimeInterval) {
        self.sourcePID = sourcePID
        self.sourceStateID = sourceStateID
        self.userData = userData
        self.timestamp = timestamp
    }

    init(_ event: NSEvent) {
        let origin = event.cgEvent
        self.init(
            sourcePID: origin?.getIntegerValueField(.eventSourceUnixProcessID),
            sourceStateID: origin?.getIntegerValueField(.eventSourceStateID),
            userData: origin?.getIntegerValueField(.eventSourceUserData),
            timestamp: event.timestamp
        )
    }
}

/// Decides whether an event came from a device. The event's own fields must look like a device's,
/// and the system's input-idle clock, which is not part of the event, must have seen activity at
/// the time of the event. Anything unknown counts as synthetic.
struct HardwareInputPolicy: Sendable {
    static let tolerance: TimeInterval = 0.25

    /// Seconds since startup, on the same clock as event timestamps.
    var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Seconds since a device was last used, or nil when the system does not say.
    var idleTime: @Sendable () -> TimeInterval? = HardwareInputPolicy.systemIdleTime

    func accepts(_ facts: InputFacts) -> Bool {
        guard facts.sourcePID == 0, facts.userData == 0 else { return false }
        // Private event sources have identifiers other than the two shared system states.
        let shared = [CGEventSourceStateID.combinedSessionState, .hidSystemState].map { Int64($0.rawValue) }
        guard let state = facts.sourceStateID, shared.contains(state) else { return false }
        let now = uptime()
        guard facts.timestamp <= now + Self.tolerance, let idle = idleTime() else { return false }
        return now - idle >= facts.timestamp - Self.tolerance
    }

    static func systemIdleTime() -> TimeInterval? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)
        guard let nanoseconds = value?.takeRetainedValue() as? NSNumber else { return nil }
        return nanoseconds.doubleValue / 1_000_000_000
    }
}
