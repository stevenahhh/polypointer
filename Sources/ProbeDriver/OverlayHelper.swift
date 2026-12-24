import AppKit
import MCPHost

/// A second ProbeDriver process that holds the stop shortcut, as another program could. It posts nothing. It
/// ends when its input closes, also when this process dies.
@MainActor
final class OverlayHelper {
    /// What it said when it was ready.
    let firstLine: String
    private let input: FileHandle

    private init(firstLine: String, input: FileHandle) {
        (self.firstLine, self.input) = (firstLine, input)
    }

    /// Nil when it does not start or says nothing within 5 s.
    static func start(_ argument: String, log: GateLog) async -> OverlayHelper? {
        let output = Pipe(), input = Pipe()
        let said = OverlayEventInbox<String>()
        output.fileHandleForReading.readabilityHandler = { handle in
            let line = String(decoding: handle.availableData, as: UTF8.self)
            handle.readabilityHandler = nil
            DispatchQueue.main.async { MainActor.assumeIsolated { said.add(line) } }
        }
        let child = try? OwnChild.start(
            ["overlay", argument], input: input.fileHandleForReading.fileDescriptor,
            output: output.fileHandleForWriting.fileDescriptor)
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        guard let child else { return nil }
        log.process(child.pid, role: .app)
        guard let index = await said.next(from: 0, timeout: 5, where: { !$0.isEmpty }) else {
            try? input.fileHandleForWriting.close()
            return nil
        }
        return OverlayHelper(firstLine: said.items[index], input: input.fileHandleForWriting)
    }

    func close() { try? input.close() }
}

/// One half of a posted click.
struct ClickHalfOrder {
    var isDown: Bool
    /// Global, with the origin at the top left.
    let point: CGPoint
    let window: Int
    /// The point in the window, from the upper left corner of its frame.
    let inWindow: CGPoint
    var style: ClickStyle
    let way: PostWay
    /// Who owns the window.
    let pid: pid_t
    let tag: Int64
    var time: CGEventTimestamp

    @MainActor
    func event() -> CGEvent? {
        let source = switch style {
        case .plain: nil as CGEventSource?
        case .forged: CGEventSource(stateID: .hidSystemState)
        case .tagged: CGEventSource(stateID: .privateState)
        }
        let event: CGEvent?
        if way.namesWindow {
            // AppKit reads the window only from an event that began as an NSEvent. For a window of this process it
            // makes the point global; for one of another process it only turns the point over, by the height of the
            // main display, and the point in the window is all the event has.
            let own = NSApplication.shared.window(withWindowNumber: window)
            let turned = CGPoint(x: inWindow.x, y: (own?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height) - inWindow.y)
            let expected = own == nil ? inWindow : point
            event = NSEvent.mouseEvent(
                with: isDown ? .leftMouseDown : .leftMouseUp, location: turned, modifierFlags: [], timestamp: 0, windowNumber: window,
                context: nil, eventNumber: 0, clickCount: 1, pressure: isDown ? 1 : 0)?.cgEvent
            event?.setSource(source)
            // Setting the location would erase the point in the window, so a wrong one is not posted.
            guard let place = event?.location, abs(place.x - expected.x) <= 1, abs(place.y - expected.y) <= 1 else { return nil }
        } else {
            event = CGEvent(
                mouseEventSource: source, mouseType: isDown ? .leftMouseDown : .leftMouseUp, mouseCursorPosition: point,
                mouseButton: .left)
        }
        if !way.passesSentinel {
            event?.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
            event?.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
            event?.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        }
        guard let event else { return nil }
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        switch style {
        case .plain: break
        case .forged:
            event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            event.setIntegerValueField(.eventSourceStateID, value: Int64(CGEventSourceStateID.hidSystemState.rawValue))
            event.setIntegerValueField(.eventSourceUserData, value: 0)
        case .tagged: event.setIntegerValueField(.eventSourceUserData, value: tag)
        }
        event.timestamp = time
        return event
    }

    func post(_ event: CGEvent) {
        if let tap = way.tap { event.post(tap: tap) } else { event.postToPid(pid) }
    }
}

/// Where a control click ended in ProbeTarget.
enum ControlEnd: String {
    case inWindow = "in its window", withoutWindow = "without its window", neverArrived = "never arrived"
    case notPosted = "not posted", notTried = "not tried"

    var isArrival: Bool { self == .inWindow || self == .withoutWindow }
}

extension TargetSession {
    /// The canvas of window A, where a click presses nothing. Global, with the origin at the top left.
    func canvas() async -> CGRect? {
        guard let reply = await request(["cmd": "canvas", "win": "A"]), reply.bool("ok") == true else { return nil }
        let values = ["x", "y", "w", "h"].compactMap { (reply.fields[$0] as? NSNumber)?.doubleValue }
        return values.count == 4 ? CGRect(x: values[0], y: values[1], width: values[2], height: values[3]) : nil
    }

    /// The control for a way on which nothing reaches the prompt: where a tagged click that is made in the same
    /// way ends in ProbeTarget. It is logged, and a way that works there but never reaches the prompt is no
    /// untested one.
    func reach(by way: PostWay, from poster: OverlayPoster) async -> ControlEnd {
        let state = await request(["cmd": "state"])
        guard let area = await canvas(), let window = (state?.fields["windowNumbers"] as? [String: Int])?["A"] else { return .notTried }
        let point = CGPoint(x: area.midX, y: area.midY)
        let start = mark
        guard poster.half(isDown: true, at: point, on: window, .tagged, way, owner: pid) else { return .notPosted }
        _ = poster.half(isDown: false, at: point, on: window, .tagged, way, owner: pid)
        let arrived = await waitFor(from: start, timeout: 1) {
            $0.kind == "event" && $0.string("at") == "app" && $0.string("type") == "leftMouseUp" && $0.bool("tagged") == true
        }
        poster.restorePointer()
        return arrived.map { $0.string("win") == "A" ? .inWindow : .withoutWindow } ?? .neverArrived
    }
}
