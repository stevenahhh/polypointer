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

/// Decides whether half a click may count as the human's: only by who sent it. The event must carry the sender
/// number 0 of a device, no user data, and one of the two shared system states.
///
/// This is a filter, not a proof. Measured on macOS 27.3 (26C62): clicks posted at the HID and session event taps
/// carry the number of the program that sent them, although it had set another one, and are refused. Real clicks
/// of a trackpad, tapped and pressed, arrived with sender 0, state 1 and no user data in 12 of 12 halves. Other
/// ways of posting were not measured. A program that can hide its number by one of them could approve a prompt. It
/// could also move the pointer or change a real click on its way here.
///
/// The time of the click is not checked. A check against `CGEventSource.secondsSinceLastEventType` refused every
/// real click: macOS gives that time on a grid of 0.5 s and shows a new click up to half a second late, in 24 of 24
/// halves not yet at delivery. Any program can read when the last real click was anyway, so the time held back no
/// forged click that the sender did not.
///
/// Clicks made by assistive or remapping software come from another process and are refused.
struct HardwareInputPolicy: Sendable {
    /// Seconds since startup, on the same clock as event timestamps.
    var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    func accepts(_ facts: InputFacts) -> Bool {
        guard facts.sourcePID == 0, facts.userData == 0 else { return false }
        // Private event sources have identifiers other than the two shared system states.
        let shared = [CGEventSourceStateID.combinedSessionState, .hidSystemState].map { Int64($0.rawValue) }
        return facts.sourceStateID.map(shared.contains) ?? false
    }
}
