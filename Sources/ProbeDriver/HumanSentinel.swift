import CoreGraphics
import Foundation

/// The in-run human input detector. The system idle clocks cannot be used during a run,
/// because harness activity can reset them (seen in some `selftest` runs, cause not isolated). This
/// listen-only session tap, on its own thread, treats every keyboard, mouse or scroll event
/// without the harness tag as human input; its callback only compares a field and dispatches.
final class HumanSentinel: @unchecked Sendable {
    private let tag: Int64
    private let onHuman: @MainActor @Sendable () -> Void
    private let lock = NSLock()
    private var fired = false
    private var lastHumanInput = 0.0
    private var taggedSeen = 0
    private var taggedWait: (target: Int, generation: Int, continuation: CheckedContinuation<Bool, Never>)?
    private var waitGeneration = 0
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?

    init(tag: UInt64, onHuman: @escaping @MainActor @Sendable () -> Void) {
        self.tag = Int64(bitPattern: tag)
        self.onHuman = onHuman
    }

    /// Starts the sentinel for a run that posts events: human input ends the run with exit 75
    /// and a "human" run file, and the "sentinel" run file tells scripts/gui-run to stop
    /// sampling the system idle clock. Returns nil when the tap cannot be created.
    @MainActor
    static func guardRun(tag: UInt64) -> HumanSentinel? {
        let sentinel = HumanSentinel(tag: tag) {
            Run.writeRunFile("human", "1")
            Run.say("human input detected; aborting (exit 75 means not run)")
            Run.finish(ExitCode.notRun)
        }
        guard sentinel.start() else { return nil }
        Run.atExit { sentinel.stop() }
        Run.writeRunFile("sentinel", "on")
        return sentinel
    }

    var secondsSinceHumanInput: Double {
        ProcessInfo.processInfo.systemUptime - lock.withLock { lastHumanInput }
    }

    var taggedEventsSeen: Int { lock.withLock { taggedSeen } }

    /// Resolves true once the tap has seen `count` tagged events, or false after `timeout`.
    func waitForTaggedEvents(atLeast count: Int, timeout: Double) async -> Bool {
        await withCheckedContinuation { continuation in
            let generation = lock.withLock { () -> Int? in
                if taggedSeen >= count { return nil }
                waitGeneration += 1
                taggedWait = (count, waitGeneration, continuation)
                return waitGeneration
            }
            guard let generation else { return continuation.resume(returning: true) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in
                let expired = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                    guard let wait = taggedWait, wait.generation == generation else { return nil }
                    taggedWait = nil
                    return wait.continuation
                }
                expired?.resume(returning: false)
            }
        }
    }

    func start() -> Bool {
        let types: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .mouseMoved, .leftMouseDragged, .rightMouseDragged,
            .otherMouseDragged, .scrollWheel,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: humanSentinelCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        self.tap = tap
        lastHumanInput = ProcessInfo.processInfo.systemUptime - IdleReading.hidIdleSeconds()
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            guard let tap = self.tap else {
                ready.signal()
                return
            }
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            lock.withLock { runLoop = CFRunLoopGetCurrent() }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "HumanSentinel"
        thread.start()
        ready.wait()
        return true
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        if let loop = lock.withLock({ runLoop }) { CFRunLoopStop(loop) }
        self.tap = nil
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let tagged = event.getIntegerValueField(.eventSourceUserData) == tag
        if tagged {
            let satisfied = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                taggedSeen += 1
                guard let wait = taggedWait, taggedSeen >= wait.target else { return nil }
                taggedWait = nil
                return wait.continuation
            }
            satisfied?.resume(returning: true)
            return
        }
        let first = lock.withLock { () -> Bool in
            lastHumanInput = now
            defer { fired = true }
            return !fired
        }
        if first { DispatchQueue.main.async { [onHuman] in onHuman() } }
    }
}

private func humanSentinelCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if let userInfo {
        Unmanaged<HumanSentinel>.fromOpaque(userInfo).takeUnretainedValue().handle(type, event)
    }
    return Unmanaged.passUnretained(event)
}
