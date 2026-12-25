import Darwin
import SeatCore
import SystemKit

/// How the watchdog reaches the system. It can only let go.
protocol ReleasingHands: Sendable {
    /// Whether a device of the person holds this down now.
    func personHolds(_ input: HeldInput) -> Bool
    func processStart(_ pid: Int32) -> ProcessStart?
    func letGo(_ input: HeldInput, in sink: InputSink, tag: Int64)
}

/// What the app holds down, as the watchdog knows it.
struct HoldKeeper {
    private struct Hold {
        let id: HoldID
        let input: HeldInput
        let sink: InputSink
        let tag: Int64
        var end: Moment
    }

    static let maxHolds = 16
    private let hands: any ReleasingHands
    private var holds: [Hold] = []

    init(hands: any ReleasingHands) { self.hands = hands }

    var nextEnd: Moment? { holds.map(\.end).min() }

    /// What the person holds in the session is not accepted, because nobody could tell later whose it is. What goes
    /// into one process is never theirs.
    mutating func handle(_ message: HoldMessage, now: Moment) -> HoldAnswer? {
        switch message {
        case .released(let id):
            holds.removeAll { $0.id == id }
            return nil
        case .check(let number):
            return HoldAnswer(number: number, isKnown: true)
        case .letGoSoon(let id, let limit):
            for index in holds.indices where holds[index].id == id { holds[index].end = min(holds[index].end, now + limit) }
            return nil
        case .hold(let id, let input, let sink, let limit, let tag):
            let isKnown = holds.count < Self.maxHolds && !holds.contains { $0.id == id } && !(sink == .session && hands.personHolds(input))
            if isKnown { holds.append(Hold(id: id, input: input, sink: sink, tag: tag, end: now + limit)) }
            return HoldAnswer(number: id.number, isKnown: isKnown)
        }
    }

    /// Lets go of what is held for too long: the app still runs, but it hangs.
    mutating func expire(now: Moment) { letGo { $0.end <= now } }

    mutating func letGoOfEverything() { letGo { _ in true } }

    /// The newest first, so keys go before the modifiers that are held around them.
    private mutating func letGo(where isDue: (Hold) -> Bool) {
        let due = holds.filter(isDue)
        holds.removeAll(where: isDue)
        for hold in due.reversed() {
            // The person pressed it meanwhile. Their own letting go ends it.
            if hold.sink == .session, hands.personHolds(hold.input) { continue }
            // The identifier may belong to another process by now.
            if case .process(let spot) = hold.sink, hands.processStart(spot.window.pid) != spot.start { continue }
            hands.letGo(hold.input, in: hold.sink, tag: hold.tag)
        }
    }
}

/// The life of the watchdog: it waits for messages, for the end of the longest allowed hold and for the end
/// of the pipe, which means that the app is gone.
enum WatchdogLoop {
    /// Returns when the pipe ended, or after a message that the app cannot have sent. Then nothing is held.
    static func run(input: Int32, output: Int32, hands: any ReleasingHands) {
        var keeper = HoldKeeper(hands: hands)
        defer { keeper.letGoOfEverything() }
        // An app that reads no answers must not keep this from letting go.
        _ = fcntl(output, F_SETFL, O_NONBLOCK)
        _ = fcntl(output, F_SETNOSIGPIPE, 1)
        guard send(.ready, to: output) else { return }
        var pending: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 16 * HoldMessage.size)
        while true {
            var descriptor = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
            let found = poll(&descriptor, 1, keeper.nextEnd.map { wait(until: $0) } ?? -1)
            guard found >= 0 || errno == EINTR else { return }
            guard found > 0 else {
                keeper.expire(now: now())
                continue
            }
            let count = read(input, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            pending += chunk[..<count]
            while pending.count >= HoldMessage.size {
                guard let message = HoldMessage(bytes: pending.prefix(HoldMessage.size)) else { return }
                pending.removeFirst(HoldMessage.size)
                if let answer = keeper.handle(message, now: now()), !send(answer, to: output) { return }
            }
            // After the messages, because what they release is not let go again.
            keeper.expire(now: now())
        }
    }

    /// Goes on while the Mac sleeps, because this limit protects the person.
    private static func now() -> Moment {
        Moment(sinceOrigin: .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))))
    }

    private static func wait(until end: Moment) -> Int32 {
        let left = end.sinceOrigin - now().sinceOrigin
        return Int32(clamping: Int(max(0, (left / .milliseconds(1)).rounded(.up))))
    }

    private static func send(_ answer: HoldAnswer, to output: Int32) -> Bool {
        let bytes = answer.bytes
        while true {
            let count = write(output, bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            return count == bytes.count
        }
    }
}
