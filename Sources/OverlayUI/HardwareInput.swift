import AppKit

/// What an event says about its origin. A sender can set these fields; whether the system
/// overwrites them on delivery is not measured.
struct InputFacts: Equatable, Sendable {
    /// The process that posted the event; 0 for a device, nil when the event has no origin record.
    var sourcePID: Int64?
    var sourceStateID: Int64?
    var userData: Int64?
    /// Seconds since startup.
    var timestamp: TimeInterval
}

extension InputFacts {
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

enum ClickHalf: Hashable, Sendable { case down, up }

/// Decides whether half a click may count as the human's. Two signals must agree: the event's own
/// fields, and the time at which the system's hardware input state last saw the same half of a
/// left click. A missing or contradicting signal refuses.
///
/// This is a filter, not a proof. Only the sender can hold a forged click back. The time cannot: every
/// program can read when the last real click was and give its own event that time, so the two agree long
/// after that click and not only within `tolerance` of it. `HIDIdleTime` is not used, because a posted
/// mouse move was measured to reset it.
///
/// Measured on macOS 27.3 (26C62): clicks posted at the HID and session event taps arrived with the number
/// of the process that posted them, although it had set another one. Other ways of posting were not measured. If
/// one of them keeps a forged sender, a program of the same user can approve a prompt. It could also move the
/// pointer or change a real click on its way here.
///
/// Clicks made by assistive or remapping software come from another process and are refused.
struct HardwareInputPolicy: Sendable {
    static let tolerance: TimeInterval = 0.25

    /// Seconds since startup, on the same clock as event timestamps.
    var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Seconds since the hardware input state saw this half of a left click; nil when unknown.
    var timeSince: @Sendable (ClickHalf) -> TimeInterval? = { half in
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: half == .down ? .leftMouseDown : .leftMouseUp)
    }

    func accepts(_ facts: InputFacts, _ half: ClickHalf) -> Bool {
        guard facts.sourcePID == 0, facts.userData == 0 else { return false }
        // Private event sources have identifiers other than the two shared system states.
        let shared = [CGEventSourceStateID.combinedSessionState, .hidSystemState].map { Int64($0.rawValue) }
        guard let state = facts.sourceStateID, shared.contains(state) else { return false }
        let now = uptime()
        guard facts.timestamp <= now + Self.tolerance, let age = timeSince(half), age >= 0 else { return false }
        return abs(now - age - facts.timestamp) <= Self.tolerance
    }
}
