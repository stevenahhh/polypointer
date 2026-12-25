import SeatCore
import Synchronization

/// What the actions of each seat still hold in a page, and the only way to post input events.
///
/// An event and the change of what is held happen in one step, and so does a release. An event is
/// therefore queued before the release, which then undoes it, or it is dropped.
final class HeldInput: Sendable {
    enum Hold: Hashable, Sendable {
        case nothing
        /// Drags of the page are intercepted, but no button is down.
        case interception
        case button
        /// The button is down and a drag may have begun, whether or not the browser reported it. Only the
        /// frame where it began can end it, which is the page itself when nil.
        case drag(from: Frame?)
        /// The parameters that let go of the key.
        case key(JSONValue)
    }

    /// A frame that runs in a process of its own, with its own session.
    struct Frame: Hashable, Sendable {
        let target: String
        let session: String
    }

    /// One action's right to post. It ends with the first release.
    final class Gesture: Sendable {
        let page: PageSession
        fileprivate let seat: SeatID
        fileprivate let id: UInt64
        private let events = Atomic<Int>(0)

        fileprivate init(page: PageSession, seat: SeatID, id: UInt64) {
            self.page = page
            self.seat = seat
            self.id = id
        }

        fileprivate func countEvent() { events.add(1, ordering: .relaxed) }

        /// Whether any event was authorized, so that something may have reached the page.
        var hasPosted: Bool { events.load(ordering: .relaxed) > 0 }
    }

    private struct Seat {
        let gesture: Gesture
        var hold = Hold.nothing
    }

    private struct State {
        var lastID: UInt64 = 0
        var seats: [SeatID: Seat] = [:]
        /// Releases that the browser has not confirmed yet.
        var releases: [SeatID: [UInt64: Task<Void, Never>]] = [:]
        /// Releases that cannot be confirmed as long as the browser runs.
        var stuck: [(pid: Int32, end: AsyncStream<Void>.Continuation)] = []
    }

    /// Outside of the page, so that letting go acts on no element. The page still sees the button go
    /// up, and Chrome reports a click on the root of the document if no drag began.
    private static let away: [String: JSONValue] = ["x": -10, "y": -10]
    private static let recoveryTimeout = Duration.seconds(5)

    private let clock: any EngineClock
    private let state = Mutex(State())

    init(clock: any EngineClock) { self.clock = clock }

    func begin(seat: SeatID, on page: PageSession) -> Gesture {
        state.withLock { state in
            state.lastID += 1
            let gesture = Gesture(page: page, seat: seat, id: state.lastID)
            state.seats[seat] = Seat(gesture: gesture)
            return gesture
        }
    }

    /// Queues one input event right after the permit allowed it.
    func post(
        _ method: String, _ params: JSONValue, holding hold: Hold, by gesture: Gesture, _ texts: TextsLook, permit: borrowing ActionPermit
    ) throws(ActionError) -> CDPCall {
        try permit.authorize(texts: texts)
        return try queue(method, params, holding: hold, by: gesture)
    }

    /// Queues an input event that the permit has allowed already.
    func queue(_ method: String, _ params: JSONValue, holding hold: Hold, by gesture: Gesture) throws(ActionError) -> CDPCall {
        gesture.countEvent()
        return try prepare(method, params, holding: hold, by: gesture)
    }

    /// Queues a command. On its own it is for one that is no input event but must be undone.
    func prepare(
        _ method: String, _ params: JSONValue, to frame: Frame? = nil, holding hold: Hold, by gesture: Gesture
    ) throws(ActionError) -> CDPCall {
        let call: CDPCall? = state.withLock { state in
            guard state.seats[gesture.seat]?.gesture === gesture else { return nil }
            state.seats[gesture.seat]?.hold = hold
            return gesture.page.send(method, params, to: frame)
        }
        guard let call else { throw .stopped }
        return call
    }

    /// Queues the end of a drag that a drop in another process has left open.
    func endDrag(from frame: Frame?, by gesture: Gesture) throws(ActionError) -> CDPCall {
        let cancel = Self.cancelDrag(from: frame)
        return try prepare(cancel.method, cancel.params, to: frame, holding: .interception, by: gesture)
    }

    /// Ends the action and lets go of what it still holds. Returns at once.
    func end(_ gesture: Gesture) {
        state.withLock { state in
            guard state.seats[gesture.seat]?.gesture === gesture else { return }
            release(gesture.seat, in: &state)
        }
    }

    /// Lets go of everything the seat holds, and returns when the browser has confirmed it or when
    /// there is no page left that could hold it.
    func releaseAll(seat: SeatID) async {
        let releases = state.withLock { state in
            release(seat, in: &state)
            return Array((state.releases[seat] ?? [:]).values)
        }
        for release in releases { await release.value }
    }

    private func release(_ seat: SeatID, in state: inout State) {
        guard let held = state.seats.removeValue(forKey: seat), held.hold != .nothing else { return }
        let page = held.gesture.page
        let commands = Self.commands(for: held.hold)
        let calls = commands.map { page.send($0.method, $0.params, to: $0.frame) }
        let id = held.gesture.id
        state.releases[seat, default: [:]][id] = Task.detached { [self] in
            await confirm(calls, commands, on: page)
            self.state.withLock { state in
                state.releases[seat]?[id] = nil
                if state.releases[seat]?.isEmpty == true { state.releases[seat] = nil }
            }
        }
    }

    private struct Command {
        let method: String
        let params: JSONValue
        var frame: Frame?
    }

    private static func cancelDrag(from frame: Frame?) -> Command {
        Command(method: "Input.dispatchDragEvent", params: .object(
            away.merging(["type": "dragCancel", "data": ["items": [], "dragOperationsMask": 0]]) { $1 }
        ), frame: frame)
    }

    /// Lets go of the button where no element of the page is, so that nothing is clicked but the root of the page.
    private static let releaseOutside = JSONValue.object(
        away.merging(["type": "mouseReleased", "button": "left", "buttons": 0, "clickCount": 1]) { $1 }
    )

    private static func commands(for hold: Hold) -> [Command] {
        let letGo = Command(method: "Input.dispatchMouseEvent", params: releaseOutside)
        let allowDrags = Command(method: "Input.setInterceptDrags", params: ["enabled": false])
        switch hold {
        case .nothing: return []
        case .interception: return [allowDrags]
        case .button: return [letGo]
        case .drag(let frame):
            // Harmless when no drag began. Without it, the page would stay in the drag and get no
            // mouse events, the person's included.
            return [cancelDrag(from: frame), letGo, allowDrags]
        case .key(let up): return [Command(method: "Input.dispatchKeyEvent", params: up)]
        }
    }

    private func confirm(_ calls: [CDPCall], _ commands: [Command], on page: PageSession) async {
        for call in calls {
            // An error is an answer too: the browser has dealt with the command.
            _ = try? await page.connection.answer(to: call, until: nil)
        }
        // A lost connection releases nothing by itself; a page that is gone holds nothing.
        guard !page.connection.isOpen, await !recover(commands, on: page) else { return }
        let ended: AsyncStream<Void>? = state.withLock { state in
            guard !page.link.hasExited else { return nil }
            let (ended, end) = AsyncStream.makeStream(of: Void.self)
            state.stuck.append((page.link.pid, end))
            return ended
        }
        if let ended { for await _ in ended {} }
    }

    /// Sends the release again over a new connection. True when it was confirmed or the page is gone.
    private func recover(_ commands: [Command], on page: PageSession) async -> Bool {
        let deadline = clock.now + Self.recoveryTimeout
        guard let connection = try? await page.link.connect(until: deadline) else { return false }
        defer { connection.close() }
        do {
            let session = try await BrowserLink.attach(page.target, on: connection, until: deadline)
            for command in commands {
                var receiver = session
                if let frame = command.frame {
                    do {
                        receiver = try await BrowserLink.attach(frame.target, on: connection, until: deadline)
                    } catch .invalidParameters {
                        continue  // the frame is gone, and its drag with it
                    }
                }
                _ = try await connection.call(command.method, command.params, session: receiver, until: deadline)
            }
            return true
        } catch {
            // This is how Chrome refuses to attach to a page that no longer exists.
            return error == .invalidParameters
        }
    }

    /// The browser process has ended and holds nothing any more. Call it after the link knows.
    func browserExited(_ pid: Int32) {
        let ends = state.withLock { state in
            defer { state.stuck.removeAll { $0.pid == pid } }
            return state.stuck.filter { $0.pid == pid }.map(\.end)
        }
        for end in ends { end.finish() }
    }
}
