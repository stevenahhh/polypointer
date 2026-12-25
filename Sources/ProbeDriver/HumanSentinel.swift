import AppKit
import Carbon
import CoreGraphics
import Foundation

/// The in-run human input detector, a listen-only session event tap on its own thread. Every
/// keyboard, mouse or scroll event without the harness tag counts as human input, except the one
/// event that `announce` allows, and except in an attended run (`Run.attended`). The system
/// idle clocks are not used during a run, because harness start-up can reset them (selftest
/// records when). Everything that ends a run happens on the tap thread, so a hung main thread
/// cannot delay it:
///   - human input, a locked screen, a disabled tap or secure event input (but see `allowSecureInput`) writes the "human" run file, asks the
///     main thread for a clean exit, and exits the process itself after `abortGrace` seconds;
///   - a heartbeat every `heartbeatInterval` seconds refreshes the "heartbeat" run file, so
///     gui-run notices a dead tap thread or a frozen process.
/// Media keys and trackpad gestures are not in the event mask (Gates/README.md).
final class HumanSentinel: @unchecked Sendable {
    static let abortGrace = 1.0
    /// For the log and the page after a run that a touch device ended.
    static let touchQuestion = "방금 트랙패드를 건드리셨는지 알려 주십시오."
    /// How long that page stays. gui-run kills the process 5 s after the abort.
    private static let questionTime = 4.0
    static let heartbeatInterval = 0.25
    static let announcementLifetime = 0.25
    private let tag: Int64
    private let onAbort: @MainActor @Sendable () -> Void
    private let lock = NSLock()
    private var aborted = false
    private var taggedSeen = 0
    private var announced: (event: Mark, until: UInt64)?
    private var taggedWait: (target: Int, generation: Int, continuation: CheckedContinuation<Bool, Never>)?
    private var waitGeneration = 0
    private var beats = 0
    private var excuse: (@Sendable () -> Bool)?
    private var endedByTouch = false
    private var isAsking = false
    private var secure: (target: pid_t, until: Double, watch: InputWatch, timer: CFRunLoopTimer)?
    private var secureTrials = 0
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var activity: (any NSObjectProtocol)?

    /// What identifies one event. An event of the owner would need the same nanosecond to match.
    private struct Mark: Equatable {
        let type: UInt32
        let time: CGEventTimestamp
        let key: Int64
        let point: CGPoint

        init(_ event: CGEvent) {
            let isKey = event.type == .keyDown || event.type == .keyUp
            type = event.type.rawValue
            time = event.timestamp
            key = isKey ? event.getIntegerValueField(.keyboardEventKeycode) : 0
            point = isKey ? .zero : CGPoint(x: event.location.x.rounded(), y: event.location.y.rounded())
        }

        func differsOnlyInTime(from other: Mark) -> Bool {
            type == other.type && key == other.key && point == other.point
        }
    }

    init(tag: UInt64, onAbort: @escaping @MainActor @Sendable () -> Void) {
        self.tag = Int64(bitPattern: tag)
        self.onAbort = onAbort
    }

    /// Starts the sentinel for a run that posts events and waits until gui-run has taken its
    /// final idle sample and written "handoff"; nothing may be posted before that. Returns nil
    /// when the tap cannot be created or gui-run does not acknowledge in time.
    @MainActor
    static func guardRun(tag: UInt64) async -> HumanSentinel? {
        let sentinel = HumanSentinel(tag: tag) { Run.finish(ExitCode.notRun) }
        guard sentinel.start() else {
            Run.say("cannot create the input sentinel tap")
            return nil
        }
        Run.atExit { sentinel.stop() }
        Run.writeRunFile("sentinel", "on")
        guard await Run.waitForRunFile("handoff", timeout: 5) else {
            Run.say("gui-run did not acknowledge the sentinel handoff")
            return nil
        }
        return sentinel
    }

    /// Allows one event without the harness tag, for cases that must post one (the overlay screen cases). Call it directly
    /// before posting exactly this event, and do not post when it returns false. Only a left click or key,
    /// down or up, can be announced, and only one at a time. The tap must see the same type, timestamp and
    /// key or point within `announcementLifetime`; the first match uses the allowance up. Everything else
    /// ends the run as human input, also a second copy of the event. The log records it, so a gate cannot
    /// use it: the checker refuses such a log, and with its logs in Gates/logs nothing is allowed.
    func announce(_ event: CGEvent) -> Bool {
        let kinds: [CGEventType: String] = [
            .leftMouseDown: "leftMouseDown", .leftMouseUp: "leftMouseUp", .keyDown: "keyDown", .keyUp: "keyUp",
        ]
        guard let kind = kinds[event.type] else { return false }
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if event.timestamp == 0 { event.timestamp = now }
        guard lock.withLock({ announced.map { $0.until < now } ?? true }),
              GateLog.recordAnnouncement(of: kind)
        else { return false }
        return lock.withLock {
            guard !aborted else { return false }
            let lifetime = UInt64(Self.announcementLifetime * 1e9)
            announced = (Mark(event), clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + lifetime)
            return true
        }
    }

    /// For a gate that measures the cursor: `excuse` says whether something other than the device under test
    /// is shown to have just moved it. Such a movement ends the run as well, but proves nothing about that
    /// device. It is called on the tap thread and may wait for about a tenth of a second.
    func excusePointer(_ excuse: @escaping @Sendable () -> Bool) { lock.withLock { self.excuse = excuse } }

    /// For the last action before the exit, when nothing is held any more. After a touch it shows the question
    /// for a few seconds, and the hard exit waits as long.
    @MainActor
    func ask(_ show: () -> Void) {
        guard lock.withLock({ () -> Bool in
            isAsking = endedByTouch
            return isAsking
        }) else { return }
        show()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: Self.questionTime))
    }

    /// Events of the harness that the tap has seen: those with the tag, and the announced ones.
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
        // App Nap would delay the heartbeat, and gui-run would take that for a dead tap.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "watching for human input")
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            guard let tap = self.tap else {
                ready.signal()
                return
            }
            let loop = CFRunLoopGetCurrent()
            lock.withLock { runLoop = loop }
            CFRunLoopAddSource(loop, CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            heartbeat()
            let beat = CFRunLoopTimerCreateWithHandler(
                kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + Self.heartbeatInterval, Self.heartbeatInterval, 0, 0
            ) { [self] _ in heartbeat() }
            CFRunLoopAddTimer(loop, beat, .commonModes)
            testHook("POLY_FAKE_HUMAN_AFTER", on: loop) { [self] in
                abort("simulated human input (POLY_FAKE_HUMAN_AFTER)", .humanInput)
            }
            testHook("POLY_DISABLE_TAP_AFTER", on: loop) { CGEvent.tapEnable(tap: tap, enable: false) }
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "HumanSentinel"
        thread.start()
        ready.wait()
        return true
    }

    /// Runs `action` on the tap thread after the number of seconds in an environment variable. Both
    /// hooks can only end a run early.
    private func testHook(_ variable: String, on loop: CFRunLoop?, _ action: @escaping () -> Void) {
        guard let seconds = ProcessInfo.processInfo.environment[variable].flatMap({ Double($0) }) else { return }
        let timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + seconds, 0, 0, 0) { _ in action() }
        CFRunLoopAddTimer(loop, timer, .commonModes)
    }

    func stop() {
        guard let tap else { return }
        lock.withLock { aborted = true }  // disabling our own tap must not read as a dead tap
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        if let loop = lock.withLock({ runLoop }) { CFRunLoopStop(loop) }
        self.tap = nil
    }

    func heartbeat() {
        if let tap, !CGEvent.tapIsEnabled(tap: tap) {
            return abort("the event tap is disabled", .tapLost)
        }
        if ScreenLock.isOn {
            return abort("the screen is locked, so secure event input is on and input goes unseen", .screenLocked)
        }
        if lock.withLock({ secure != nil }) {
            checkSecureInput()
        } else if SecureInput.isOn {
            return abort("secure event input is on, so key events are hidden from the tap; \(SecureInput.holderDescription)", .secureInput)
        }
        let count = lock.withLock { () -> Int in
            beats += 1
            return beats
        }
        Run.writeRunFile("heartbeat", "\(count)")
    }

    /// Lets ProbeTarget take secure event input for one trial. Meanwhile every 50 ms, and around everything that is
    /// posted, the clock of the HID system is read: input at a moment at which nothing was posted ends the run as
    /// human input. False when the trial must not start.
    func allowSecureInput(heldBy target: pid_t) -> Bool {
        guard !Run.attended, !SecureInput.isOn, let last = HIDClock.lastInput() else { return false }
        let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.05, 0.05, 0, 0) { [weak self] _ in
            self?.checkSecureInput()
        }
        guard let timer, let loop = lock.withLock({ () -> CFRunLoop? in
            guard !aborted, secure == nil, secureTrials < SecureInput.trialsPerRun else { return nil }
            secureTrials += 1
            secure = (target, HIDClock.now() + SecureInput.longest, InputWatch(last: last), timer)
            return runLoop
        }) else { return false }
        Run.writeRunFile("secure", "\(target)")
        CFRunLoopAddTimer(loop, timer, .commonModes)
        return true
    }

    /// Everything that is posted while secure input is allowed goes through here. After input of the person nothing is
    /// posted any more.
    func posting(_ post: () -> Void) {
        SecureInput.post(ifFree: checkSecureInput) {
            lock.withLock { secure?.watch.willPost(at: HIDClock.now()) }
            post()
            lock.withLock { secure?.watch.posted(at: HIDClock.now()) }
        }
    }

    /// From now on secure input ends the run again.
    func endSecureInput() {
        checkSecureInput()
        lock.withLock {
            if let timer = secure?.timer { CFRunLoopTimerInvalidate(timer) }
            secure = nil
        }
    }

    /// False when the run ends.
    @discardableResult
    private func checkSecureInput() -> Bool {
        let isOn = SecureInput.isOn, front = NSWorkspace.shared.frontmostApplication?.processIdentifier, holder = SecureInput.holder
        let found = lock.withLock { () -> (String, GateLog.AbortCause)? in
            guard let allowed = secure else { return nil }
            if secure?.watch.isForeign(HIDClock.lastInput()) == true { return ("input that was not posted, while secure event input was allowed", .humanInput) }
            guard isOn else { return nil }
            return SecureInput.refusal(now: HIDClock.now(), until: allowed.until, target: allowed.target, front: front, holder: holder)
                .map { ("\($0); \(SecureInput.holderDescription)", .secureInput) }
        }
        if let found { abort(found.0, found.1) }
        return found == nil
    }

    /// Ends the run from the tap thread: the "human" run file first, then a clean exit on the
    /// main thread, and a hard exit with status 75 if the main thread has not exited in time.
    private func abort(_ reason: String, _ cause: GateLog.AbortCause, byTouch: Bool = false) {
        let first = lock.withLock { () -> Bool in
            defer { aborted = true }
            if !aborted { endedByTouch = byTouch }
            return !aborted
        }
        guard first else { return }
        Run.writeRunFile("human", "\(Date().timeIntervalSince1970) \(cause.rawValue) \(reason)")
        Run.say("aborting: \(reason) (exit 75 means not run)")
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.abortGrace) { [self] in
            if lock.withLock({ isAsking }) { Thread.sleep(forTimeInterval: Self.questionTime) }
            Run.say("the main thread did not exit in time; exiting from the sentinel")
            Run.writeRunFile("exit", "\(ExitCode.notRun)")
            _exit(ExitCode.notRun)
        }
        GateLog.abortActive(cause, detail: byTouch ? ["question": Self.touchQuestion] : [:])
        DispatchQueue.main.async { [onAbort] in onAbort() }
    }

    /// Whether macOS marks a pointer event as coming from a touch device, such as the trackpad.
    static func isFromTouchDevice(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.mouseEventSubtype) == Int64(NSEvent.EventSubtype.touch.rawValue)
    }

    /// Called on the tap thread for every event. Of input without the tag it keeps only whether the
    /// pointer moved: for a gate that measures the cursor (mouse-seize) that is an outcome.
    func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            return abort("the event tap was disabled (\(type == .tapDisabledByTimeout ? "timeout" : "user input"))", .tapLost)
        }
        if event.getIntegerValueField(.eventSourceUserData) == tag {
            lock.withLock { countOwnEvent() }?.resume(returning: true)
            return
        }
        let mark = Mark(event), now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var changed = false
        let allowed = lock.withLock { () -> Bool in
            guard let one = announced else { return false }
            changed = mark.differsOnlyInTime(from: one.event) && now <= one.until + 1_000_000_000
            guard mark == one.event, now <= one.until else { return false }
            announced = nil
            return true
        }
        if allowed { lock.withLock { countOwnEvent() }?.resume(returning: true) }
        if allowed || Run.attended { return }
        let moves: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let isMove = moves.contains(type), excuse = lock.withLock { excuse }
        let isTouch = isMove && excuse != nil && Self.isFromTouchDevice(event)
        // The reason differs, so that a test does not take a changed event for the owner.
        abort(changed ? "human input, or the announced event with another time or too late"
                : isTouch ? "human input, by a touch device" : "human input",
              !isMove ? .humanInput : isTouch || excuse?() == true ? .otherPointer : .pointerMoved, byTouch: isTouch)
    }

    /// Call it with the lock held, and resume what it returns without the lock.
    private func countOwnEvent() -> CheckedContinuation<Bool, Never>? {
        taggedSeen += 1
        guard let wait = taggedWait, taggedSeen >= wait.target else { return nil }
        taggedWait = nil
        return wait.continuation
    }
}

enum ScreenLock {
    /// Whether the screen is locked, or about to be: loginwindow turns secure event input on first.
    static var isOn: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if session["CGSSessionScreenIsLocked"] as? Bool == true { return true }
        guard let holder = session["kCGSSessionSecureInputPID"] as? Int32 else { return false }
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(holder, &path, UInt32(path.count))
        return String(decoding: path.prefix(Int(max(0, length))), as: UTF8.self).hasSuffix("/loginwindow")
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
