import CoreGraphics
import Foundation
import IOKit

/// The system idle clocks scripts/gui-run checks before a run: HIDIdleTime and CoreGraphics'
/// HID-state idle time. Recorded during a run only as a diagnosis of what resets them.
struct IdleReading {
    let hid: Double
    let coreGraphics: Double
    let at: Double

    static func now() -> IdleReading {
        IdleReading(hid: hidIdleSeconds(), coreGraphics: coreGraphicsIdleSeconds(), at: ProcessInfo.processInfo.systemUptime)
    }

    func notReset(by later: IdleReading, _ detector: KeyPath<IdleReading, Double>) -> Bool {
        later[keyPath: detector] - self[keyPath: detector] >= (later.at - at) - 0.05
    }

    private static func hidIdleSeconds() -> Double {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber
        return Double(value?.uint64Value ?? 0) / 1e9
    }

    private static func coreGraphicsIdleSeconds() -> Double {
        let anyInput = unsafeBitCast(UInt32.max, to: CGEventType.self)
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput)
    }
}
