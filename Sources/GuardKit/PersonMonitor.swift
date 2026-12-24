import AppKit
import Foundation

/// All that is ever kept of an event of the person.
public enum PersonSignal: Sendable {
    case input
    /// Input of the person would no longer be seen.
    case lost
}

public protocol PersonMonitor: Sendable {
    /// Reports from its own thread until it is stopped. Nil when it cannot see the input of the person.
    func watch(_ report: @escaping @Sendable (PersonSignal) -> Void) -> (any PersonWatch)?
}

public protocol PersonWatch: Sendable {
    var isSeeing: Bool { get }
    func stop()
}

/// Sees every key, button, movement and scroll that does not carry the tag of this app. What another program
/// posts counts as the person's. Media keys are not seen. Whether the tap gets gestures of the trackpad is not
/// documented; `PointerTarget` sees what they do to the screen.
public struct TapPersonMonitor: PersonMonitor {
    private let tag: Int64

    /// `tag` is what this app sets as `eventSourceUserData` on everything it posts.
    public init(tag: Int64) { self.tag = tag }

    public func watch(_ report: @escaping @Sendable (PersonSignal) -> Void) -> (any PersonWatch)? {
        TapWatch(tag: tag, report: report)
    }

    private static let eventTypes: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel, .tabletPointer, .tabletProximity,
    ]
    /// Core Graphics has no names for these, AppKit has.
    private static let gestureTypes: [NSEvent.EventType] = [.gesture, .beginGesture, .endGesture, .swipe, .magnify, .smartMagnify, .rotate]
    static let mask = (eventTypes.map { CGEventMask($0.rawValue) } + gestureTypes.map { CGEventMask($0.rawValue) })
        .reduce(CGEventMask(0)) { $0 | 1 << $1 }

    /// Nil for an event of this app.
    static func signal(_ type: CGEventType, _ event: CGEvent, tag: Int64) -> PersonSignal? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { return .lost }
        return event.getIntegerValueField(.eventSourceUserData) == tag ? nil : .input
    }
}

private final class TapWatch: PersonWatch, @unchecked Sendable {
    private let tag: Int64
    private let report: @Sendable (PersonSignal) -> Void
    private var tap: CFMachPort?
    /// Both are set before `init` returns and never change again.
    private var loop: CFRunLoop?

    init?(tag: Int64, report: @escaping @Sendable (PersonSignal) -> Void) {
        (self.tag, self.report) = (tag, report)
        // It only listens, so nothing of the person waits for this app.
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: TapPersonMonitor.mask,
            callback: { _, type, event, info in
                info.map { Unmanaged<TapWatch>.fromOpaque($0).takeUnretainedValue().saw(type, event) }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
        guard tap != nil else { return nil }
        let isRunning = DispatchSemaphore(value: 0)
        // The thread keeps this object until the tap is gone.
        let thread = Thread { [self] in
            guard let tap, let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
            loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            isRunning.signal()
            CFRunLoopRun()
            CFMachPortInvalidate(tap)
        }
        thread.name = "PersonMonitor"
        thread.qualityOfService = .userInteractive
        thread.start()
        guard isRunning.wait(timeout: .now() + 1) == .success else {
            // Without its port the loop of a thread that starts later ends at once.
            tap.map(CFMachPortInvalidate)
            return nil
        }
    }

    var isSeeing: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    func stop() {
        guard let tap, let loop else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        // As work of the loop, so that it also ends one that has not started yet.
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(loop) }
        CFRunLoopWakeUp(loop)
    }

    private func saw(_ type: CGEventType, _ event: CGEvent) {
        if let signal = TapPersonMonitor.signal(type, event, tag: tag) { report(signal) }
    }
}
