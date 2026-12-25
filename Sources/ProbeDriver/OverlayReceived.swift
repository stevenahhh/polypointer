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
