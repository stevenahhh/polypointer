import CoreGraphics
import Foundation
import SeatCore
import SystemKit
import Testing
@testable import GuardKit

private let start = ProcessStart(seconds: 7, microseconds: 8)
private let inProcess = InputSink.process(WindowSpot(window: WindowRef(pid: 300, windowID: 0xFFFF_FFFE), start: start, point: CGPoint(x: -4.5, y: 9)))

private func hold(
    _ number: UInt64, _ input: HeldInput = .left, _ sink: InputSink = .session, limit: Duration = .seconds(5)
) -> HoldMessage {
    .hold(HoldID(number: number), input, sink, limit: limit, tag: 42)
}

private func at(_ seconds: Int) -> Moment { Moment(sinceOrigin: .seconds(seconds)) }

/// Nil when none arrives within ten seconds.
private func nextMessage(_ descriptor: Int32) -> HoldMessage? {
    var waiting = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
    var bytes = [UInt8](repeating: 0, count: HoldMessage.size)
    guard poll(&waiting, 1, 10_000) == 1, read(descriptor, &bytes, bytes.count) == bytes.count else { return nil }
    return HoldMessage(bytes: bytes)
}

@Suite struct HoldMessageTests {
    @Test(arguments: [
        hold(1), hold(.max, .button(31)), hold(3, .key(code: 0xFFFF, flags: .max), limit: .milliseconds(1)), hold(5, .left, inProcess),
        .hold(HoldID(number: 4), .shift, .session, limit: .seconds(60), tag: -1), .released(HoldID(number: 9)), .check(10), .letGoSoon(HoldID(number: 11), within: .milliseconds(500)),
    ])
    func messageArrivesAsItWasSent(_ message: HoldMessage) {
        #expect(message.bytes.count == HoldMessage.size)
        #expect(HoldMessage(bytes: message.bytes) == message)
    }

    @Test func everythingElseIsNoMessage() {
        let good = hold(1, .left, inProcess).bytes
        #expect(HoldMessage(bytes: good.dropLast()) == nil)
        // The version, the kind of message, of input and of sink, a button that does not exist, a place
        // that is no number, a limit of days, and a key or another button in a process.
        for (index, value) in [(0, 2), (1, 3), (2, 2), (3, 2), (4, 1), (17, 1), (39, 0x7F), (52, 1), (2, 1), (16, 1)] as [(Int, UInt8)] {
            var bad = good
            bad[index] = value
            if index == 39 { bad[38] = 0xF0 }
            #expect(HoldMessage(bytes: bad) == nil, "byte \(index)")
        }
        var noProcess = good
        noProcess.replaceSubrange(56..<60, with: [1, 0, 0, 0])
        #expect(HoldMessage(bytes: noProcess) == nil)
    }
}

@Suite struct HoldKeeperTests {
    private let hands = FakeReleasingHands()

    private func keeper(_ messages: HoldMessage...) -> HoldKeeper {
        var keeper = HoldKeeper(hands: hands)
        for message in messages { _ = keeper.handle(message, now: at(0)) }
        return keeper
    }

    @Test func letsGoOfExactlyWhatIsStillHeldTheNewestFirst() {
        var keeper = keeper(hold(1, .shift), hold(2), hold(3, .button(1)), .released(HoldID(number: 2)))
        keeper.letGoOfEverything()
        keeper.letGoOfEverything()
        #expect(hands.record.all == ["up button 1 tag 42", "up key 56 tag 42"])
    }

    @Test func letsGoOfAHoldThatLastsTooLongAndOfNoOther() {
        var keeper = keeper(hold(1, limit: .seconds(5)), hold(2, .shift, limit: .seconds(9)))
        #expect(keeper.nextEnd == at(5))
        keeper.expire(now: at(4))
        #expect(hands.record.all == [])
        keeper.expire(now: at(5))
        #expect(hands.record.all == ["up button 0 tag 42"])
        #expect(keeper.nextEnd == at(9))
        #expect(keeper.handle(.released(HoldID(number: 1)), now: at(6)) == nil, "the app woke up and lets go too")
        keeper.letGoOfEverything()
        #expect(hands.record.all == ["up button 0 tag 42", "up key 56 tag 42"])
    }

    @Test func hurryingOnlyMakesAnEndEarlier() {
        var keeper = keeper(
            hold(1, limit: .seconds(1)), hold(2, .shift, limit: .seconds(9)), hold(3, .button(1), limit: .seconds(9)),
            .letGoSoon(HoldID(number: 1), within: .seconds(3)), .letGoSoon(HoldID(number: 2), within: .seconds(3))
        )
        #expect(keeper.nextEnd == at(1))
        keeper.expire(now: at(1))
        #expect(keeper.nextEnd == at(3))
        keeper.expire(now: at(3))
        #expect(hands.record.all == ["up button 0 tag 42", "up key 56 tag 42"])
        #expect(keeper.nextEnd == at(9), "another gesture keeps what it holds")
    }

    @Test func neverLetsGoOfWhatThePersonHolds() {
        var keeper = keeper(hold(1), hold(2, .shift))
        hands.person(holds: [.left])
        keeper.letGoOfEverything()
        #expect(hands.record.all == ["up key 56 tag 42"])
        #expect(keeper.handle(hold(3), now: at(0)) == HoldAnswer(number: 3, isKnown: false))
        #expect(keeper.nextEnd == nil)
    }

    @Test func aProcessThatReusedTheIdentifierGetsNothing() {
        hands.started(300, at: start)
        var keeper = keeper(hold(1, .left, inProcess), hold(2, .left, inProcess, limit: .seconds(1)))
        keeper.expire(now: at(1))
        hands.started(300, at: ProcessStart(seconds: 7, microseconds: 9))
        keeper.letGoOfEverything()
        #expect(hands.record.all == ["up button 0 in process tag 42"])
    }

    /// They hold the same button in their own app. The release into the other one is not theirs.
    @Test func aButtonOfThePersonKeepsNothingDownInAnotherProcess() {
        hands.started(300, at: start)
        hands.person(holds: [.left])
        var keeper = keeper()
        #expect(keeper.handle(hold(1, .left, inProcess), now: at(0))?.isKnown == true)
        keeper.letGoOfEverything()
        #expect(hands.record.all == ["up button 0 in process tag 42"])
    }

    @Test func acceptsNoHoldTwiceAndNoEndlessNumber() {
        var keeper = keeper()
        for number in 1...UInt64(HoldKeeper.maxHolds) {
            #expect(keeper.handle(hold(number), now: at(0)) == HoldAnswer(number: number, isKnown: true))
        }
        #expect(keeper.handle(hold(1), now: at(0))?.isKnown == false)
        #expect(keeper.handle(hold(99), now: at(0))?.isKnown == false)
    }
}

/// The real loop and the real link over real pipes; only the hands are fake.
@Suite(.timeLimit(.minutes(1))) struct WatchdogLinkTests {
    private let hands = FakeReleasingHands()
    private let clock = FakeClock()

    private struct Running {
        let link: WatchdogLink
        let ended: Signal
    }

    private func startWatchdog() async throws -> Running {
        let messages = Pipe(), answers = Pipe()
        let (input, output) = (dup(messages.fileHandleForReading.fileDescriptor), dup(answers.fileHandleForWriting.fileDescriptor))
        let link = WatchdogLink(
            output: dup(messages.fileHandleForWriting.fileDescriptor), input: dup(answers.fileHandleForReading.fileDescriptor),
            tag: 42, clock: clock
        )
        let ended = Signal()
        Thread { [hands] in
            WatchdogLoop.run(input: input, output: output, hands: hands)
            close(input)
            close(output)
            ended.fire()
        }.start()
        try await link.becomesReady()
        return Running(link: link, ended: ended)
    }

    @Test func theEndOfTheAppLetsGoOfWhatItStillHeld() async throws {
        try await appThatDiesWhileItHolds().wait()
        #expect(hands.record.all == ["up button 0 tag 42"])
    }

    /// Owns the only link, so the pipe closes when it returns, as at the end of a process.
    private func appThatDiesWhileItHolds() async throws -> Signal {
        let running = try await startWatchdog()
        _ = try #require(await running.link.willHold(.left, in: .session, for: .seconds(50)))
        let second = try #require(await running.link.willHold(.shift, in: .session, for: .seconds(50)))
        running.link.didRelease(second)
        return running.ended
    }

    @Test func anAppThatHangsLosesItsHoldWhileItRuns() async throws {
        let running = try await startWatchdog()
        _ = try #require(await running.link.willHold(.left, in: .session, for: .milliseconds(1)))
        await hands.letGoOfOne.wait()
        #expect(hands.record.all == ["up button 0 tag 42"])
        #expect(running.link.isAvailable)
    }

    @Test func nothingIsKnownOfWhatThePersonHolds() async throws {
        let running = try await startWatchdog()
        hands.person(holds: [.left])
        #expect(await running.link.willHold(.left, in: .session, for: .seconds(5)) == nil)
    }

    @Test func withoutAnAnswerInTimeNothingMayBePressed() async throws {
        // Nobody reads the messages.
        let messages = Pipe(), answers = Pipe()
        let link = WatchdogLink(
            output: dup(messages.fileHandleForWriting.fileDescriptor), input: dup(answers.fileHandleForReading.fileDescriptor),
            tag: 42, clock: clock
        )
        #expect(await link.willHold(.left, in: .session, for: .seconds(5)) == nil, "it is not ready")
        try answers.fileHandleForWriting.write(contentsOf: HoldAnswer.ready.bytes)
        try await link.becomesReady()
        async let answer = link.willHold(.left, in: .session, for: .seconds(5))
        await clock.slept.wait()
        // The time goes on only once the message is there. If it were over before, none would be sent.
        let reading = messages.fileHandleForReading.fileDescriptor
        #expect(nextMessage(reading) == hold(1))
        clock.advance(by: WatchdogLink.answerTimeout)
        #expect(await answer == nil)
        #expect(nextMessage(reading) == .released(HoldID(number: 1)), "it may know by now")
    }

    @Test func aWatchdogThatEndedMakesHoldingUnavailable() async throws {
        let messages = Pipe(), answers = Pipe()
        let link = WatchdogLink(
            output: dup(messages.fileHandleForWriting.fileDescriptor), input: dup(answers.fileHandleForReading.fileDescriptor),
            tag: 42, clock: clock
        )
        try answers.fileHandleForWriting.write(contentsOf: HoldAnswer.ready.bytes)
        try await link.becomesReady()
        async let answer = link.willHold(.left, in: .session, for: .seconds(5))
        await clock.slept.wait()
        try answers.fileHandleForWriting.close()
        #expect(await answer == nil)
        #expect(!link.isAvailable)
        #expect(await link.willHold(.left, in: .session, for: .seconds(5)) == nil)
    }

    @Test func whoeverWatchesHearsThatTheWatchdogEnded() async throws {
        let messages = Pipe(), answers = Pipe(), lost = Signal(), late = Signal()
        let link = WatchdogLink(
            output: dup(messages.fileHandleForWriting.fileDescriptor), input: dup(answers.fileHandleForReading.fileDescriptor),
            tag: 42, clock: clock
        )
        let watch = link.whenLost { lost.fire() }
        try answers.fileHandleForWriting.close()
        await lost.wait()
        #expect(!link.isAvailable)
        _ = link.whenLost { late.fire() }
        await late.wait()
        watch.stop()
    }

    @Test func aWatchdogThatHangsIsLost() async throws {
        let messages = Pipe(), answers = Pipe(), lost = Signal()
        let link = WatchdogLink(
            output: dup(messages.fileHandleForWriting.fileDescriptor), input: dup(answers.fileHandleForReading.fileDescriptor),
            tag: 42, clock: clock
        )
        try answers.fileHandleForWriting.write(contentsOf: HoldAnswer.ready.bytes)
        try await link.becomesReady()
        let watch = link.whenLost { lost.fire() }
        let reading = messages.fileHandleForReading.fileDescriptor
        // It answers once, so it is asked again, and then no more.
        #expect(nextMessage(reading) == .check(2))
        try answers.fileHandleForWriting.write(contentsOf: HoldAnswer(number: 2, isKnown: true).bytes)
        await clock.isAwaited(at: clock.now + WatchdogLink.checkInterval)
        #expect(link.isAvailable)
        clock.advance(by: WatchdogLink.checkInterval)
        #expect(nextMessage(reading) == .check(3))
        clock.advance(by: WatchdogLink.checkTimeout)
        await lost.wait()
        #expect(!link.isAvailable)
        watch.stop()
    }

    @Test func aMessageThatTheAppCannotHaveSentEndsTheWatchdog() async throws {
        let messages = Pipe(), answers = Pipe()
        try messages.fileHandleForWriting.write(contentsOf: hold(1).bytes + [UInt8](repeating: 0xFF, count: HoldMessage.size))
        let ended = Signal()
        Thread { [hands] in
            WatchdogLoop.run(
                input: messages.fileHandleForReading.fileDescriptor, output: answers.fileHandleForWriting.fileDescriptor, hands: hands
            )
            ended.fire()
        }.start()
        await ended.wait()
        #expect(hands.record.all == ["up button 0 tag 42"])
    }
}

@Suite(.timeLimit(.minutes(1))) struct TrustedParentTests {
    /// The tests are signed by no team, so this is a stranger that starts the real program.
    @Test func theProgramObeysNoOtherParent() async throws {
        let program = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "FocusWatchdog")
        let candidates = [program, Bundle(for: FakeClock.self).bundleURL.deletingLastPathComponent().appending(path: "FocusWatchdog")]
        let found = try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) })
        let process = Process(), answers = Pipe()
        process.executableURL = found
        process.standardInput = Pipe()
        process.standardOutput = answers
        let ended = Signal()
        process.terminationHandler = { _ in ended.fire() }
        try process.run()
        let limit = Task {
            try await Task.sleep(for: .seconds(10))
            // It ignores SIGTERM.
            ProcessSignal.send(SIGKILL, to: .ownChild(process.processIdentifier))
        }
        await ended.wait()
        limit.cancel()
        #expect(process.terminationStatus == 77)
        #expect(try answers.fileHandleForReading.readToEnd() ?? Data() == Data(), "it never said that it is ready")
    }

    @Test func aTeamIsOnlyEverAName() {
        #expect(TrustedParent.requirement(team: "ABCDE12345")?.contains("= \"ABCDE12345\"") == true)
        for team in ["", "A\" or anchor apple", "abc"] { #expect(TrustedParent.requirement(team: team) == nil) }
    }
}

private extension WatchdogLink {
    /// The answer arrives on the thread of the link, which has no event for it. Yields, never sleeps.
    func becomesReady() async throws {
        while !isAvailable {
            try Task.checkCancellation()
            await Task.yield()
        }
    }
}
