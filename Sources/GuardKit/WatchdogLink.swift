import Darwin
import Foundation
import SeatCore
import Synchronization

/// The app's end of the watchdog. The app makes one before it offers a backend that holds input, and keeps it.
/// It is never started again by itself: without it such a backend offers nothing.
public final class WatchdogLink: HoldReporting {
    /// The answer of a watchdog that runs takes far less.
    public static let answerTimeout = Duration.milliseconds(50)
    static let checkInterval = Duration.milliseconds(100)
    static let checkTimeout = Duration.milliseconds(250)

    private struct State {
        var isReady = false
        var hasEnded = false
        var lastNumber: UInt64 = 0
        var waiting: [UInt64: CheckedContinuation<Bool, Never>] = [:]
        var watchers: [UInt64: @Sendable () -> Void] = [:]
        var isChecking = false
    }

    private let output: Int32
    private let tag: Int64
    private let clock: any EngineClock
    private let state = Mutex(State())
    /// Kept so that the system can collect it when it ends.
    private let process: Process?

    /// `tag` marks the events of this app; the watchdog puts it on what it posts.
    public static func start(_ program: URL, tag: Int64, clock: any EngineClock) throws -> WatchdogLink {
        let messages = Pipe(), answers = Pipe()
        let process = Process()
        process.executableURL = program
        process.environment = [:]
        process.currentDirectoryURL = URL(filePath: "/")
        process.standardInput = messages.fileHandleForReading
        process.standardOutput = answers.fileHandleForWriting
        process.standardError = FileHandle.nullDevice
        // Another child that inherited this end would keep the pipe open after the app is gone.
        let output = fcntl(messages.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        let input = fcntl(answers.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        do {
            guard output >= 0, input >= 0 else { throw POSIXError(.EMFILE) }
            for descriptor in [messages.fileHandleForWriting, answers.fileHandleForReading] { try descriptor.close() }
            try process.run()
        } catch {
            for descriptor in [output, input] where descriptor >= 0 { close(descriptor) }
            throw error
        }
        for descriptor in [messages.fileHandleForReading, answers.fileHandleForWriting] { try? descriptor.close() }
        return WatchdogLink(output: output, input: input, tag: tag, clock: clock, process: process)
    }

    /// Owns both descriptors.
    init(output: Int32, input: Int32, tag: Int64, clock: any EngineClock, process: Process? = nil) {
        (self.output, self.tag, self.clock, self.process) = (output, tag, clock, process)
        _ = fcntl(output, F_SETNOSIGPIPE, 1)
        // A watchdog that does not read must not hold up a release.
        _ = fcntl(output, F_SETFL, O_NONBLOCK)
        let thread = Thread { [weak self] in
            var bytes: [UInt8] = []
            var chunk = [UInt8](repeating: 0, count: 16 * HoldAnswer.size)
            while true {
                let count = read(input, &chunk, chunk.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                bytes += chunk[..<count]
                while bytes.count >= HoldAnswer.size {
                    self?.received(HoldAnswer(bytes: bytes.prefix(HoldAnswer.size)))
                    bytes.removeFirst(HoldAnswer.size)
                }
            }
            close(input)
            self?.lose()
        }
        thread.name = "WatchdogLink"
        thread.start()
    }

    deinit { close(output) }

    public var isAvailable: Bool { state.withLock { $0.isReady && !$0.hasEnded } }

    public func willHold(_ input: HeldInput, in sink: InputSink, for limit: Duration) async -> HoldID? {
        guard isAvailable else { return nil }
        let (number, isKnown) = await ask(within: Self.answerTimeout) { [tag] in
            .hold(HoldID(number: $0), input, sink, limit: min(limit, HoldMessage.longestHold), tag: tag)
        }
        if isKnown { return HoldID(number: number) }
        // It may know by now, and nothing is pressed.
        didRelease(HoldID(number: number))
        return nil
    }

    public func whenLost(_ lost: @escaping @Sendable () -> Void) -> any HoldWatch {
        let (number, isFirst) = state.withLock { state -> (UInt64?, Bool) in
            guard !state.hasEnded else { return (nil, false) }
            state.lastNumber += 1
            state.watchers[state.lastNumber] = lost
            defer { state.isChecking = true }
            return (state.lastNumber, !state.isChecking)
        }
        if number == nil { lost() }
        if isFirst { Task { await check() } }
        return Watch { [weak self] in _ = self?.state.withLock { state in number.map { state.watchers[$0] = nil } } }
    }

    private struct Watch: HoldWatch {
        let end: @Sendable () -> Void
        func stop() { end() }
    }

    /// Only while somebody watches, which is during a gesture. The end of a watchdog is seen without this; one
    /// that hangs is not.
    private func check() async {
        while state.withLock({ state in
            state.isChecking = !state.watchers.isEmpty
            return state.isChecking
        }) {
            guard await ask(within: Self.checkTimeout, { .check($0) }).isKnown else { return lose() }
            try? await clock.sleep(until: clock.now + Self.checkInterval)
        }
    }

    private func ask(within limit: Duration, _ message: (UInt64) -> HoldMessage) async -> (number: UInt64, isKnown: Bool) {
        let number = state.withLock { state in
            state.lastNumber += 1
            return state.lastNumber
        }
        let message = message(number)
        let end = clock.now + limit
        let timer = Task { [clock, weak self] in
            guard (try? await clock.sleep(until: end)) != nil else { return }
            self?.settle(number, isKnown: false)
        }
        defer { timer.cancel() }
        let isKnown = await withCheckedContinuation { continuation in
            let isWaiting = state.withLock { state in
                guard !state.hasEnded else { return false }
                state.waiting[number] = continuation
                return true
            }
            if !isWaiting { return continuation.resume(returning: false) }
            // The time can be over before it waits, on a Mac that is very busy.
            if clock.now >= end || !send(message) { settle(number, isKnown: false) }
        }
        return (number, isKnown)
    }

    public func didRelease(_ hold: HoldID) { _ = send(.released(hold)) }
    public func letGoSoon(_ hold: HoldID, within limit: Duration) {
        _ = send(.letGoSoon(hold, within: min(limit, HoldMessage.longestHold)))
    }

    /// A message is smaller than what a pipe takes in one piece, so it goes whole or not at all.
    private func send(_ message: HoldMessage) -> Bool {
        let bytes = message.bytes
        return write(output, bytes, bytes.count) == bytes.count
    }

    private func received(_ answer: HoldAnswer) {
        if answer == .ready { return state.withLock { $0.isReady = true } }
        settle(answer.number, isKnown: answer.isKnown)
    }

    private func settle(_ number: UInt64, isKnown: Bool) {
        state.withLock { $0.waiting.removeValue(forKey: number) }?.resume(returning: isKnown)
    }

    /// It ended or it hangs. It is not asked again, even if it goes on.
    private func lose() {
        let (waiting, watchers) = state.withLock { state in
            state.hasEnded = true
            defer { (state.waiting, state.watchers) = ([:], [:]) }
            return (Array(state.waiting.values), Array(state.watchers.values))
        }
        for continuation in waiting { continuation.resume(returning: false) }
        for lost in watchers { lost() }
    }
}
