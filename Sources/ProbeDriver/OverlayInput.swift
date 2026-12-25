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
    /// Nowhere: the event reached ProbeDriver, but AppKit found no window for it.
    enum Place: String, Sendable { case allow, deny, prompt, field, other, nowhere }
    enum Origin: String, Sendable { case device, harness, other, unknown }
    enum Mark: String, Sendable { case none, harness, other }

    let isDown: Bool
    let place: Place
    /// Known to be an event of the harness, by its time or its origin.
    let isPosted: Bool
    let origin: Origin
    let state: Int64
    let userData: Mark
    /// Seconds since startup, as in the event and when it arrived.
    let timestamp: Double
    let arrivedAt: Double
    /// Seconds since the hardware state saw this half; negative when unknown.
    let hardwareAge: Double

    var isOnPrompt: Bool { [.allow, .deny, .prompt].contains(place) }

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

    /// The refusals for something a program would have to forge. The time is not one: every program can read when
    /// the last real click was and give its own event that time.
    var fieldRefusals: [String] { refusals.filter { $0 != "time" } }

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
    /// To a process, with the number of the window and the point in it, as an attacker would do it. AppKit finds
    /// no window for the events of the last two. For a window of another process such an event has the point in the
    /// window as its global point, so it may not go to a tap, where it could reach a window of the owner.
    case processWindow = "process window"

    var namesWindow: Bool { self == .processWindow }

    var tap: CGEventTapLocation? {
        switch self {
        case .hid: .cghidEventTap
        case .session: .cgSessionEventTap
        case .annotated: .cgAnnotatedSessionEventTap
        case .process, .processWindow: nil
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

/// Nothing changes the events after they are made but the thread that posts them.
struct PreparedKey: @unchecked Sendable {
    fileprivate let events: [CGEvent]
    fileprivate let tap: CGEventTapLocation

    func post() {
        for event in events {
            event.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            event.post(tap: tap)
        }
    }
}

/// Posts left clicks, one half at a time, and keys. A click goes only to a window of ProbeDriver or
/// ProbeTarget that is on top at that point, checked directly before posting. Only the run itself posts: a
/// second process that posts on request would lend the permission of ProbeDriver to whoever starts it.
@MainActor
final class OverlayPoster {
    private let tag: Int64
    let sentinel: HumanSentinel
    private let keySource = CGEventSource(stateID: .privateState)
    /// The press that was posted and not released yet.
    private var held: ClickHalfOrder?
    private var pointerBefore: CGPoint?
    /// ProbeTarget, once it runs.
    var target: pid_t?
    private static var times: Set<CGEventTimestamp> = []
    /// Ways on which macOS gives a posted event another time. The sentinel cannot match an announced
    /// event there, so such a click is posted only in an attended run.
    private(set) var changedTime: Set<PostWay> = []

    init(tag: UInt64, sentinel: HumanSentinel) {
        self.tag = Int64(bitPattern: tag)
        self.sentinel = sentinel
        Run.atExit { [self] in
            releaseHeld()
            restorePointer()
        }
    }

    /// The time of an event says nothing about its origin to the product.
    static func isOwn(_ event: CGEvent) -> Bool { times.contains(event.timestamp) }

    func canPost(_ style: ClickStyle, _ way: PostWay) -> Bool {
        style == .tagged || Run.attended || !way.passesSentinel || !changedTime.contains(way)
    }

    /// `point` is global with the origin at the top left. False when nothing was posted. A release that ends
    /// a posted press goes where that press went; every other half needs `window` on top. `owner` is the
    /// process that must own the window, because the number of a window comes from ProbeTarget.
    func half(
        isDown: Bool, at point: CGPoint, on window: Int, _ style: ClickStyle, _ way: PostWay, owner: pid_t = getpid(),
        time: CGEventTimestamp? = nil
    ) -> Bool {
        if pointerBefore == nil { pointerBefore = CGEvent(source: nil)?.location }
        guard canPost(style, way) else { return false }
        // What is posted there was seen in the app in front and not in the window under the point.
        if way == .annotated {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard front == getpid() || front != nil && front == target else { return false }
        }
        let time = time ?? clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if !isDown, var half = held {
            (half.isDown, half.style, half.time) = (false, style, time)
            return post(half)
        }
        guard let frame = Self.frame(of: window, owner: owner), Self.windowOnTop(at: point) == window else { return false }
        return post(ClickHalfOrder(
            isDown: isDown, point: point, window: window, inWindow: CGPoint(x: point.x - frame.minX, y: point.y - frame.minY), style: style,
            way: way, pid: owner, tag: tag, time: time))
    }

    /// The frame of a window, global with the origin at the top left. Nil unless `owner` owns it.
    static func frame(of window: Int, owner: pid_t) -> CGRect? {
        guard let info = info(window), (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == owner,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary
        else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    /// Moves the pointer while a posted press is held. The window of the press must be on top there.
    func drag(by delta: CGSize) -> Bool {
        guard var half = held, let tap = half.way.tap else { return false }
        half.point = CGPoint(x: half.point.x + delta.width, y: half.point.y + delta.height)
        guard Self.windowOnTop(at: half.point) == half.window, let event = Self.dragEvent(to: half.point, tag: tag) else { return false }
        event.post(tap: tap)
        held = half
        return true
    }

    static func dragEvent(to point: CGPoint, tag: Int64) -> CGEvent? {
        let event = CGEvent(
            mouseEventSource: CGEventSource(stateID: .privateState), mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left)
        event?.setIntegerValueField(.eventSourceUserData, value: tag)
        return event
    }

    /// After clicks between those of the owner, whose pointer stays where it is.
    func finish(ownerReleased: Bool) {
        if !ownerReleased { releaseHeld() }
        held = nil
        pointerBefore = nil
    }

    private func releaseHeld() {
        guard var half = held else { return }
        (half.isDown, half.style, half.time) = (false, .tagged, clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        _ = post(half)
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

    private func post(_ half: ClickHalfOrder) -> Bool {
        guard let event = half.event() else { return false }
        // A tap may deliver by the point of the event itself. The release of a posted press must go out anyway.
        let endsPress = !half.isDown && held != nil
        if half.way.tap != nil, !endsPress, Self.windowOnTop(at: event.location) != half.window { return false }
        Self.times.insert(half.time)
        if half.style != .tagged, half.way.passesSentinel, !Run.attended, !sentinel.announce(event) { return false }
        half.post(event)
        held = half.isDown ? half : nil
        return true
    }

    /// Presses and releases a key with the harness tag, at a tap or directly to a process.
    func key(_ code: CGKeyCode, flags: CGEventFlags = [], tap: CGEventTapLocation? = nil, pid: pid_t = getpid()) {
        for event in keyEvents(code, flags) {
            if let tap { event.post(tap: tap) } else { event.postToPid(pid) }
        }
    }

    private func keyEvents(_ code: CGKeyCode, _ flags: CGEventFlags) -> [CGEvent] {
        let events = [true, false].compactMap { CGEvent(keyboardEventSource: keySource, virtualKey: code, keyDown: $0) }
        for event in events {
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: tag)
        }
        return events.count == 2 ? events : []
    }

    /// The same press at a tap, made now and posted later, on any thread.
    func preparedKey(_ code: CGKeyCode, flags: CGEventFlags, tap: CGEventTapLocation) -> PreparedKey {
        PreparedKey(events: keyEvents(code, flags), tap: tap)
    }

    /// Whether the frontmost ordinary window is one of `pid`. The window server answers on any thread, at that moment.
    nonisolated static func ownsFrontWindow(_ pid: pid_t) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let front = list.first { ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 }
        return (front?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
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

    /// The window of ProbeDriver that is on top at a point, or nil. The window server says who owns it.
    static func ownWindow(at point: CGPoint) -> Int? {
        let window = windowOnTop(at: point)
        return frame(of: window, owner: getpid())?.contains(point) == true ? window : nil
    }

    /// What the window server tells about a window, or nil when it is on no list.
    private static func info(_ window: Int) -> [String: Any]? {
        guard let id = CGWindowID(exactly: window), id != 0 else { return nil }
        return (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?
            .first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id }
    }

    static func tops(at points: [CGPoint]) -> [TopWindows.Top] {
        points.map { point in
            let window = windowOnTop(at: point)
            return TopWindows.Top(
                window: window, isListed: info(window) != nil,
                isKnown: NSApplication.shared.windows.contains { $0.windowNumber == window })
        }
    }

    /// What a click at a point of `item` would hit, for the log: never the name of another application.
    static func cover(at point: CGPoint, of item: CGRect, target: pid_t?) -> [String: Any] {
        func layer(_ info: [String: Any]?) -> Int? { (info?[kCGWindowLayer as String] as? NSNumber)?.intValue }
        let top = windowOnTop(at: point), found = info(top)
        let pid = (found?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
        var detail: [String: Any] = ["owner": top == 0 ? "no window" : ownerKind(pid, target: target, path: pid.flatMap(executable))]
        detail["layer"] = layer(found)
        if let bounds = found?[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds) {
            detail["coversWholeItem"] = frame.contains(item)
        }
        // Whether the window of the menu lies below it.
        var next = top
        for depth in 1...20 where next != 0 {
            next = NSWindow.windowNumber(at: flip(point), belowWindowWithWindowNumber: next)
            guard next != 0, frame(of: next, owner: getpid()) != nil else { continue }
            detail["ownWindowBelow"] = ["depth": depth, "layer": layer(info(next)) ?? -1]
            break
        }
        return detail
    }

    static func ownerKind(_ pid: pid_t?, target: pid_t?, path: String?) -> String {
        guard let pid else { return "not on the window list" }
        if pid == getpid() { return "ProbeDriver" }
        if pid == target { return "ProbeTarget" }
        return path?.hasPrefix("/System/") == true ? "a process of macOS" : "another application"
    }

    private static func executable(_ pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
    }

    /// The numbers of the windows of ProbeDriver on the screen at the level of menus, the front one first.
    static func ownMenuWindows() -> [Int] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.filter {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == getpid()
                && ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == NSWindow.Level.popUpMenu.rawValue
        }.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue }
    }

    /// Points of a menu item to try, the middle first. Something that covers one part of it need not cover another.
    static func points(of item: CGRect) -> [CGPoint] {
        [0.5, 0.25, 0.75, 0.1, 0.9].map { CGPoint(x: item.minX + item.width * $0, y: item.midY) }
    }

    /// 0 when there is none. AppKit answers 0 everywhere until its app object exists; its event loop need not run.
    static func windowOnTop(at point: CGPoint) -> Int {
        _ = NSApplication.shared
        return NSWindow.windowNumber(at: flip(point), belowWindowWithWindowNumber: 0)
    }

    /// Between AppKit's coordinates and those of events; the same both ways.
    static func flip(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y)
    }
}

/// Where half a posted click ended.
enum ClickEnd: String, Sendable {
    case notPosted = "not posted", neverArrived = "never arrived", withoutWindow = "arrived without a window"
    case otherWindow = "arrived in another window", overPrompt = "arrived over the prompt, beside the button"
    case overButton = "arrived over the button", inButton = "pressed the button"
    /// Something arrived that cannot be told from a click of the owner.
    case unrecognized = "arrived, but not recognized"

    /// `seen` is every such half that reached ProbeDriver since the posting.
    init(_ seen: [ClickFact], button: ClickFact.Place) {
        guard let own = seen.first(where: { $0.place == button }) ?? seen.first(where: \.isPosted) else {
            self = seen.isEmpty ? .neverArrived : .unrecognized
            return
        }
        self = switch own.place {
        case button: .overButton
        case .nowhere: .withoutWindow
        case .field, .other: .otherWindow
        case .allow, .deny, .prompt: .overPrompt
        }
    }
}

/// Clicks a button of the prompt and says where both halves ended.
@MainActor
struct PromptClicker {
    struct Result {
        var facts: [ClickFact] = []
        var ends: [ClickEnd] = []
        /// Halves on the prompt that are not known to be posted. They may be the owner's.
        var strangers = 0

        /// Nil only when the button got both halves. Otherwise the first thing that went wrong.
        var missing: String? {
            guard ends.count == 2 else { return ClickEnd.notPosted.rawValue }
            if ends == [.inButton, .overButton] { return nil }
            return (ends[0] == .inButton ? ends[1] : ends[0]).rawValue
        }
    }

    let stage: OverlayStage
    let poster: OverlayPoster
    let inbox: OverlayEventInbox<Happening>

    /// `shown` is the mark of the inbox at which the prompt appeared, if clicks since then matter.
    func click(_ button: NSView, _ place: ClickFact.Place, _ style: ClickStyle, _ way: PostWay, shown: Int? = nil) async -> Result {
        var result = Result()
        let start = shown ?? inbox.mark
        // Not a late half of a tagged control click.
        func mayBeOwn(_ fact: ClickFact) -> Bool { style == .tagged || fact.userData != .harness }
        guard let point = OverlayStage.center(of: button), let window = button.window?.windowNumber else { return result }
        for isDown in [true, false] {
            let mark = inbox.mark
            guard poster.half(isDown: isDown, at: point, on: window, style, way) else {
                result.ends.append(.notPosted)
                break
            }
            // Without its first half the second one is still posted, so that no button stays down.
            let found = await inbox.next(from: mark, timeout: 1) {
                $0.click.map { $0.isDown == isDown && $0.place == place && mayBeOwn($0) } == true
            }
            if let fact = found.flatMap({ inbox.items[$0].click }) { result.facts.append(fact) }
            await OverlayStage.delivered()
            var end = ClickEnd(inbox.items.dropFirst(mark).compactMap(\.click).filter { $0.isDown == isDown && mayBeOwn($0) }, button: place)
            // The highlight shows that the button itself got the press, and not only the app.
            if isDown, end == .overButton, (button as? NSButton)?.isHighlighted == true { end = .inButton }
            result.ends.append(end)
        }
        result.strangers = inbox.items.dropFirst(start).compactMap(\.click).count { !$0.isPosted && $0.isOnPrompt }
        return result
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
