import AppKit

/// Things that happened, in order, and one-shot waits for the next one that matches.
@MainActor
final class OverlayEventInbox<Element> {
    private final class Waiter {
        let matches: (Element) -> Bool
        let continuation: CheckedContinuation<Int?, Never>
        var timer: (any DispatchSourceTimer)?

        init(matches: @escaping (Element) -> Bool, continuation: CheckedContinuation<Int?, Never>) {
            self.matches = matches
            self.continuation = continuation
        }
    }

    private(set) var items: [Element] = []
    private(set) var isClosed = false
    private var waiters: [Waiter] = []

    var mark: Int { items.count }

    func add(_ item: Element) {
        guard !isClosed else { return }
        items.append(item)
        for waiter in waiters where waiter.matches(item) { resolve(waiter, items.count - 1) }
    }

    /// The index of the first match at or after `mark`; nil after `timeout` or once the inbox is closed.
    func next(from mark: Int, timeout: Double? = nil, where matches: @escaping (Element) -> Bool) async -> Int? {
        if isClosed { return nil }
        if let found = items.indices.dropFirst(mark).first(where: { matches(items[$0]) }) { return found }
        return await withCheckedContinuation { continuation in
            let waiter = Waiter(matches: matches, continuation: continuation)
            waiters.append(waiter)
            guard let timeout else { return }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.resolve(waiter, nil) } }
            timer.resume()
            waiter.timer = timer
        }
    }

    func close() {
        isClosed = true
        for waiter in waiters { resolve(waiter, nil) }
    }

    private func resolve(_ waiter: Waiter, _ index: Int?) {
        guard let position = waiters.firstIndex(where: { $0 === waiter }) else { return }
        waiters.remove(at: position)
        waiter.timer?.cancel()
        waiter.continuation.resume(returning: index)
    }
}

/// Half a left click as a window of ProbeDriver received it. It holds nothing about the person but
/// the origin and the times of the event.
struct ClickFact: Equatable, Sendable {
    enum Place: String, Sendable { case allow, deny, prompt, field, other }
    enum Origin: String, Sendable { case device, harness, other, unknown }
    enum Mark: String, Sendable { case none, harness, other }

    let isDown: Bool
    let place: Place
    /// Known to be an event of the harness, by its number, its time or its origin.
    let isPosted: Bool
    let origin: Origin
    let state: Int64
    let userData: Mark
    /// Seconds since startup, as in the event and when it arrived.
    let timestamp: Double
    let arrivedAt: Double
    /// Seconds since the hardware state saw this half; negative when unknown.
    let hardwareAge: Double

    /// The event looks as if a device had sent it.
    var looksLikeHardware: Bool { origin == .device && userData == .none && (state == 0 || state == 1) }

    /// Why `HardwareInputPolicy` refuses this half, by the same comparison on the values at arrival.
    /// Empty when it accepts.
    var refusals: [String] {
        let isNearHardware = hardwareAge >= 0 && timestamp <= arrivedAt + 0.25 && abs(arrivedAt - hardwareAge - timestamp) <= 0.25
        return [
            (origin != .device, "origin"), (userData != .none, "userData"), (state != 0 && state != 1, "state"),
            (!isNearHardware, "time"),
        ].filter(\.0).map(\.1)
    }

    var json: [String: Any] {
        [
            "half": isDown ? "down" : "up", "place": place.rawValue, "origin": origin.rawValue, "state": Int(state),
            "userData": userData.rawValue, "eventAgeMs": Self.ms(arrivedAt - timestamp), "hardwareAgeMs": Self.ms(hardwareAge),
            "posted": isPosted, "refusedFor": refusals,
        ]
    }

    private static func ms(_ seconds: Double) -> Double { (seconds * 10_000).rounded() / 10 }
}

enum Happening {
    case click(ClickFact)
    /// A key arrived at ProbeDriver. Never which one.
    case key(isDown: Bool, isTagged: Bool)
    case button(GuideButton)
    case pointerEnteredField
    case menuOpened
    case displaysChanged

    var click: ClickFact? { if case .click(let fact) = self { fact } else { nil } }
}

/// Watches the events that reach ProbeDriver and passes every one on unchanged.
@MainActor
final class ClickReceiver {
    private var monitor: Any?

    init(tag: UInt64, inbox: OverlayEventInbox<Happening>, place: @escaping @MainActor (NSEvent) -> ClickFact.Place) {
        let mark = Int64(bitPattern: tag)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .keyDown, .keyUp]) { event in
            MainActor.assumeIsolated {
                if event.type == .keyDown || event.type == .keyUp {
                    let isTagged = event.cgEvent?.getIntegerValueField(.eventSourceUserData) == mark
                    inbox.add(.key(isDown: event.type == .keyDown, isTagged: isTagged))
                } else {
                    inbox.add(.click(Self.fact(event, mark: mark, place: place(event))))
                }
            }
            return event
        }
    }

    private static func fact(_ event: NSEvent, mark: Int64, place: ClickFact.Place) -> ClickFact {
        let isDown = event.type == .leftMouseDown
        let source = event.cgEvent
        let origin: ClickFact.Origin = switch source?.getIntegerValueField(.eventSourceUnixProcessID) {
        case nil: .unknown
        case 0?: .device
        case Int64(getpid())?: .harness
        default: .other
        }
        let data = source?.getIntegerValueField(.eventSourceUserData) ?? 0
        return ClickFact(
            isDown: isDown, place: place, isPosted: origin == .harness || source.map(OverlayPoster.isOwn) == true, origin: origin, state: source?.getIntegerValueField(.eventSourceStateID) ?? -2,
            userData: data == 0 ? .none : data == mark ? .harness : .other, timestamp: event.timestamp,
            arrivedAt: ProcessInfo.processInfo.systemUptime,
            hardwareAge: CGEventSource.secondsSinceLastEventType(
                .hidSystemState, eventType: isDown ? .leftMouseDown : .leftMouseUp)
        )
    }
}

/// Where a program can hand an event to the system.
enum PostWay: String, CaseIterable, Sendable {
    case hid, session, annotated, process

    var tap: CGEventTapLocation? {
        switch self {
        case .hid: .cghidEventTap
        case .session: .cgSessionEventTap
        case .annotated: .cgAnnotatedSessionEventTap
        case .process: nil
        }
    }

    /// The sentinel listens at the session tap and sees only what enters before it.
    var passesSentinel: Bool { self == .hid || self == .session }
}

enum ClickStyle: String, Sendable {
    /// Nothing about the origin is set.
    case plain
    /// The fields say that a device sent it.
    case forged
    /// Carries the harness tag, which the prompt refuses for that alone.
    case tagged
}

/// Posts left clicks, one half at a time, and keys. A click goes only to a window of ProbeDriver or
/// ProbeTarget that is on top at that point, checked directly before posting.
@MainActor
final class OverlayPoster {
    private let tag: Int64
    private let sentinel: HumanSentinel
    private let keySource = CGEventSource(stateID: .privateState)
    private var heldAt: (point: CGPoint, way: PostWay)?
    private var pointerBefore: CGPoint?
    private static var numbers: Set<Int64> = []
    private static var times: Set<CGEventTimestamp> = []
    /// Ways on which macOS gives a posted event another time. The sentinel cannot match an announced
    /// event there, so such a click is posted only in an attended run.
    private(set) var changedTime: Set<PostWay> = []

    init(tag: UInt64, sentinel: HumanSentinel) {
        self.tag = Int64(bitPattern: tag)
        self.sentinel = sentinel
        Run.atExit { [self] in
            if let heldAt { _ = post(isDown: false, at: heldAt.point, .tagged, heldAt.way) }
            restorePointer()
        }
    }

    /// The number and the time of an event say nothing about its origin to the product.
    static func isOwn(_ event: CGEvent) -> Bool {
        numbers.contains(event.getIntegerValueField(.mouseEventNumber)) || times.contains(event.timestamp)
    }

    func canPost(_ style: ClickStyle, _ way: PostWay) -> Bool {
        style == .tagged || Run.attended || !way.passesSentinel || !changedTime.contains(way)
    }

    /// `point` is global with the origin at the top left. False when nothing was posted. A release that ends
    /// a posted press goes to the window of that press; every other half needs `window` on top.
    func half(
        isDown: Bool, at point: CGPoint, on window: Int, _ style: ClickStyle, _ way: PostWay, time: CGEventTimestamp? = nil
    ) -> Bool {
        if pointerBefore == nil { pointerBefore = CGEvent(source: nil)?.location }
        guard canPost(style, way), !isDown && heldAt != nil || Self.windowOnTop(at: point) == window else { return false }
        return post(isDown: isDown, at: point, style, way, window: window, time: time)
    }

    /// After clicks between those of the owner, whose pointer stays where it is.
    func finish(ownerReleased: Bool) {
        if let heldAt, !ownerReleased { _ = post(isDown: false, at: heldAt.point, .tagged, heldAt.way) }
        heldAt = nil
        pointerBefore = nil
    }

    /// Moves the pointer without an event. The second call ends the pause in which macOS ignores the mouse.
    static func warp(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Puts the pointer back where it was before the first click. A warp posts no event.
    func restorePointer() {
        if let pointerBefore { Self.warp(to: pointerBefore) }
        pointerBefore = nil
    }

    private func post(isDown: Bool, at point: CGPoint, _ style: ClickStyle, _ way: PostWay, window: Int = 0, time: CGEventTimestamp? = nil)
        -> Bool
    {
        let source = switch style {
        case .plain: nil as CGEventSource?
        case .forged: CGEventSource(stateID: .hidSystemState)
        case .tagged: keySource
        }
        guard let event = CGEvent(
            mouseEventSource: source, mouseType: isDown ? .leftMouseDown : .leftMouseUp, mouseCursorPosition: point,
            mouseButton: .left)
        else { return false }
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        let number = 0x5000_0000 + Int64(Self.numbers.count)
        event.setIntegerValueField(.mouseEventNumber, value: number)
        Self.numbers.insert(number)
        switch style {
        case .plain: break
        case .forged:
            event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            event.setIntegerValueField(.eventSourceStateID, value: Int64(CGEventSourceStateID.hidSystemState.rawValue))
            event.setIntegerValueField(.eventSourceUserData, value: 0)
        case .tagged: event.setIntegerValueField(.eventSourceUserData, value: tag)
        }
        if let time { event.timestamp = time }
        if style != .tagged, way.passesSentinel, !Run.attended {
            guard sentinel.announce(event) else { return false }
        } else if event.timestamp == 0 {
            event.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        }
        Self.times.insert(event.timestamp)
        if let tap = way.tap {
            event.post(tap: tap)
        } else {
            // Nobody looks for the window of an event that skips the window server.
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
            event.postToPid(getpid())
        }
        heldAt = isDown ? (point, way) : nil
        return true
    }

    /// Presses and releases a key with the harness tag, at a tap or directly to a process.
    func key(_ code: CGKeyCode, flags: CGEventFlags = [], tap: CGEventTapLocation? = nil, pid: pid_t = getpid()) {
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: keySource, virtualKey: code, keyDown: isDown) else { return }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: tag)
            if let tap { event.post(tap: tap) } else { event.postToPid(pid) }
        }
    }

    /// A pointer move with the tag to where the pointer is, so nothing moves.
    func still(_ way: PostWay) {
        guard let location = CGEvent(source: nil)?.location, let event = CGEvent(
            mouseEventSource: keySource, mouseType: .mouseMoved, mouseCursorPosition: location, mouseButton: .left)
        else { return }
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        if let tap = way.tap { event.post(tap: tap) } else { event.postToPid(getpid()) }
    }

    /// Finds out on which ways a posted click keeps its time, with tagged clicks that cannot end the
    /// run. Without an answer the way counts as changed.
    func measureTimes(at point: CGPoint, on window: Int) async -> [String: Any] {
        var result: [String: Any] = [:]
        for way in PostWay.allCases where way.passesSentinel {
            let watch = TimeWatch(mark: tag)
            let sent = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let posted = half(isDown: true, at: point, on: window, .tagged, way, time: sent)
            if posted { _ = half(isDown: false, at: point, on: window, .tagged, way) }
            let seen = posted ? await watch.first(timeout: 1) : nil
            watch.stop()
            if seen != sent { changedTime.insert(way) }
            result[way.rawValue] = seen == nil ? "not seen" : seen == sent ? "kept" : "changed"
        }
        restorePointer()
        return result
    }

    static func windowOnTop(at point: CGPoint) -> Int {
        NSWindow.windowNumber(at: flip(point), belowWindowWithWindowNumber: 0)
    }

    /// Between AppKit's coordinates and those of events; the same both ways.
    static func flip(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y)
    }
}

/// Clicks a button of the prompt and says which halves arrived over it.
@MainActor
struct PromptClicker {
    let stage: OverlayStage
    let poster: OverlayPoster
    let inbox: OverlayEventInbox<Happening>

    /// `missing` is nil only when both halves arrived.
    func click(_ button: NSView, _ place: ClickFact.Place, _ style: ClickStyle, _ way: PostWay) async
        -> (facts: [ClickFact], missing: String?)
    {
        guard let point = OverlayStage.center(of: button), let window = button.window?.windowNumber else {
            return ([], "the button has no place")
        }
        var facts: [ClickFact] = []
        var missing: String?
        for isDown in [true, false] {
            let mark = inbox.mark
            guard poster.half(isDown: isDown, at: point, on: window, style, way) else {
                missing = "a half was not posted"
                break
            }
            // Without its first half the second one is still posted, so that no button stays down.
            let found = await inbox.next(from: mark, timeout: 1) { $0.click?.isDown == isDown && $0.click?.place == place }
            if let fact = found.flatMap({ inbox.items[$0].click }) { facts.append(fact) } else { missing = "a half did not arrive" }
            await OverlayStage.delivered()
            // The highlight shows that the button itself got the press, and not only the app.
            if isDown, missing == nil, (button as? NSButton)?.isHighlighted != true { missing = "the button did not get the press" }
        }
        return (facts, missing)
    }
}

/// The time of the first tagged button press at the session tap, where the sentinel compares it too.
@MainActor
final class TimeWatch {
    @MainActor
    private final class Seen {
        let mark: Int64
        let inbox = OverlayEventInbox<CGEventTimestamp>()
        init(mark: Int64) { self.mark = mark }
    }

    private let seen: Seen
    private var tap: CFMachPort?

    init(mark: Int64) {
        seen = Seen(mark: mark)
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
            eventsOfInterest: CGEventMask(1) << CGEventType.leftMouseDown.rawValue,
            callback: { _, _, event, context in
                if let context {
                    let seen = Unmanaged<Seen>.fromOpaque(context).takeUnretainedValue()
                    let (mark, time) = (event.getIntegerValueField(.eventSourceUserData), event.timestamp)
                    // The tap runs on the main run loop.
                    MainActor.assumeIsolated { if mark == seen.mark { seen.inbox.add(time) } }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(seen).toOpaque())
        if let tap {
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0), .commonModes)
        }
    }

    func first(timeout: Double) async -> CGEventTimestamp? {
        await seen.inbox.next(from: 0, timeout: timeout) { _ in true }.map { seen.inbox.items[$0] }
    }

    func stop() {
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
    }
}
