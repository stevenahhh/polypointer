import AppKit
import Carbon
import IOKit

/// Secure event input hides the keys of the person from every tap. One case needs it for about a second, and
/// then the sentinel looks at the clock of the HID system instead.
enum SecureInput {
    /// ProbeTarget gives it back by itself after 1 s.
    static let longest = 1.5
    static let trialsPerRun = 4
    /// Input before such a run would mean that the person is there.
    static let idleRequired = 600.0

    static var isOn: Bool { IsSecureEventInputEnabled() }

    /// The process that macOS names as the holder.
    static var holder: pid_t? {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value
    }

    static var holderDescription: String {
        guard let pid = holder else { return "macOS does not say which process holds it" }
        var name = [CChar](repeating: 0, count: 256)
        proc_name(pid, &name, UInt32(name.count))
        let text = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return "process \(pid)\(text.isEmpty ? "" : " (\(text))") holds it"
    }

    /// Why the run must end although a trial announced secure input, or nil.
    static func refusal(now: Double, until: Double, target: pid_t, front: pid_t?, holder: pid_t?) -> String? {
        if now > until { return "secure event input stayed on for longer than \(longest) s" }
        if front != target { return "secure event input is on while ProbeTarget is not in front" }
        return holder == target ? nil : "secure event input is not held by ProbeTarget"
    }

    /// Posts only if the look directly before it finds nothing.
    static func post(ifFree isFree: () -> Bool, _ post: () -> Void) {
        if isFree() { post() }
    }

    /// Whether gui-run saw no input for long enough before the run.
    static func isIdleEnough(_ seconds: String?) -> Bool { seconds.flatMap(Double.init).map { $0 >= idleRequired } ?? false }
}

/// HIDIdleTime of the HID system. Unlike the clock of CGEventSource it moves at once; that one records an event at
/// most every half second and shows it half a second later (logs of screen run 7).
enum HIDClock {
    static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

    /// When the last input came, in seconds since startup; nil when that cannot be read.
    static func lastInput() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        // A read that was interrupted would show a wrong moment.
        for _ in 0..<5 {
            let before = now()
            guard let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber
            else { return nil }
            let after = now()
            if after - before < 0.001 { return (before + after) / 2 - Double(value.uint64Value) / 1e9 }
        }
        return nil
    }
}

/// Tells input of the person from posted events by their time alone.
struct InputWatch {
    /// How far the moment of the last input varies between reads without any input; 0.09 ms were measured.
    static let jitter = 0.001
    static let before = 0.002, after = 0.015

    private(set) var last: Double
    private var posts: [ClosedRange<Double>] = []

    init(last: Double) { self.last = last }

    /// Call it before posting, and `posted` afterwards.
    mutating func willPost(at time: Double) { posts.append((time - Self.before)...(.infinity)) }

    mutating func posted(at time: Double) {
        guard let open = posts.popLast() else { return }
        posts.append(open.lowerBound...(time + Self.after))
    }

    /// Whether `reading` shows input that was not posted. One that cannot be read counts as such.
    mutating func isForeign(_ reading: Double?) -> Bool {
        guard let reading else { return true }
        guard reading - last > Self.jitter else { return false }
        last = reading
        return !posts.contains { $0.contains(reading) }
    }
}
