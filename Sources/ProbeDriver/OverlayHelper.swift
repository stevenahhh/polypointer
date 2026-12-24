import AppKit

/// A second ProbeDriver process for what another program would do. It ends when its input closes, also
/// when this process dies.
@MainActor
final class OverlayHelper {
    let pid: pid_t
    /// What it said when it was ready.
    let firstLine: String
    private let input: FileHandle

    private init(pid: pid_t, firstLine: String, input: FileHandle) {
        (self.pid, self.firstLine, self.input) = (pid, firstLine, input)
    }

    /// Nil when it does not start or says nothing within 5 s.
    static func start(_ argument: String, log: GateLog) async -> OverlayHelper? {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["overlay", argument]
        // It is not a run of its own.
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("POLY_") }
        let output = Pipe(), input = Pipe()
        (process.standardOutput, process.standardInput) = (output, input)
        let said = OverlayEventInbox<String>()
        output.fileHandleForReading.readabilityHandler = { handle in
            let line = String(decoding: handle.availableData, as: UTF8.self)
            handle.readabilityHandler = nil
            DispatchQueue.main.async { MainActor.assumeIsolated { said.add(line) } }
        }
        guard (try? process.run()) != nil else { return nil }
        log.process(process.processIdentifier, role: .app)
        guard let index = await said.next(from: 0, timeout: 5, where: { !$0.isEmpty }) else {
            try? input.fileHandleForWriting.close()
            return nil
        }
        return OverlayHelper(pid: process.processIdentifier, firstLine: said.items[index], input: input.fileHandleForWriting)
    }

    func send(_ line: Data) -> Bool { (try? input.write(contentsOf: line + Data([0x0A]))) != nil }

    func close() { try? input.close() }

    /// `overlay --post-clicks`: posts one half of a click for every line until its input closes.
    static func postClicks() async -> Int32 {
        print("ready")
        fflush(stdout)
        await Task.detached {
            while let line = readLine() {
                if let half = try? JSONDecoder().decode(ClickHalfOrder.self, from: Data(line.utf8)) {
                    await MainActor.run { _ = half.event().map(half.post) }
                }
            }
        }.value
        return ExitCode.ok
    }
}

/// One half of a posted click, complete enough for another process to post it.
struct ClickHalfOrder: Codable {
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
            // AppKit reads the window only from an event that began as an NSEvent. For a window of another
            // process NSEvent only turns the point over, by the height of the main display.
            let turned = CGPoint(x: inWindow.x, y: CGDisplayBounds(CGMainDisplayID()).height - inWindow.y)
            event = NSEvent.mouseEvent(
                with: isDown ? .leftMouseDown : .leftMouseUp, location: turned, modifierFlags: [], timestamp: 0, windowNumber: window,
                context: nil, eventNumber: 0, clickCount: 1, pressure: isDown ? 1 : 0)?.cgEvent
            event?.setSource(source)
            // Setting the location would erase the point in the window, so a wrong one is not posted.
            guard let place = event?.location, abs(place.x - inWindow.x) <= 1, abs(place.y - inWindow.y) <= 1 else { return nil }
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

extension TargetSession {
    /// The canvas of window A, where a click presses nothing. Global, with the origin at the top left.
    func canvas() async -> CGRect? {
        guard let reply = await request(["cmd": "canvas", "win": "A"]), reply.bool("ok") == true else { return nil }
        let values = ["x", "y", "w", "h"].compactMap { (reply.fields[$0] as? NSNumber)?.doubleValue }
        return values.count == 4 ? CGRect(x: values[0], y: values[1], width: values[2], height: values[3]) : nil
    }

    /// The control for a way on which nothing reaches the prompt: where a tagged click that is made in the same
    /// way ends in ProbeTarget. It is logged and changes no verdict.
    func reach(by way: PostWay, from poster: OverlayPoster) async -> String {
        let state = await request(["cmd": "state"])
        let frame = (state?.fields["frames"] as? [String: [String: Any]])?["A"]
        guard let area = await canvas(), let window = (state?.fields["windowNumbers"] as? [String: Int])?["A"],
              let x = (frame?["x"] as? NSNumber)?.doubleValue, let y = (frame?["y"] as? NSNumber)?.doubleValue
        else { return "not tried" }
        let point = CGPoint(x: area.midX, y: area.midY), corner = CGPoint(x: x, y: y)
        let start = mark
        guard poster.half(isDown: true, at: point, on: window, .tagged, way, owner: (pid, corner)) else { return "not posted" }
        _ = poster.half(isDown: false, at: point, on: window, .tagged, way, owner: (pid, corner))
        let arrived = await waitFor(from: start, timeout: 1) {
            $0.kind == "event" && $0.string("at") == "app" && $0.string("type") == "leftMouseUp" && $0.bool("tagged") == true
        }
        poster.restorePointer()
        return arrived.map { $0.string("win") == "A" ? "in its window" : "without its window" } ?? "never arrived"
    }
}
