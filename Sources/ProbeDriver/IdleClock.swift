import CoreGraphics
import Foundation
import IOKit

/// Three idle clocks: the HID system's HIDIdleTime and CoreGraphics' HID-state idle time,
/// which scripts/gui-run checks before a run, and HumanSentinel's time since the last
/// untagged event, which is the detector during a run.
struct IdleReading {
    let hid: Double
    let coreGraphics: Double
    let human: Double
    let at: Double

    @MainActor
    static func now(_ sentinel: HumanSentinel) -> IdleReading {
        IdleReading(
            hid: hidIdleSeconds(), coreGraphics: coreGraphicsIdleSeconds(),
            human: sentinel.secondsSinceHumanInput, at: ProcessInfo.processInfo.systemUptime)
    }

    func notReset(by later: IdleReading, _ detector: KeyPath<IdleReading, Double>) -> Bool {
        later[keyPath: detector] - self[keyPath: detector] >= (later.at - at) - 0.05
    }

    static func hidIdleSeconds() -> Double {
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
