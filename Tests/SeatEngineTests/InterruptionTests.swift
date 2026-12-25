import Dispatch
import SeatCore
import Testing
@testable import SeatEngine

private let click = Fixture.click
private let verifiedClick = Fixture.verifiedClick

@Suite struct Interruption {
    @Test func stopDuringAGestureInvalidatesThePermit() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        try await h.stop()
        #expect(try await value(action).outcome == .stopped(.humanStop, eventsPosted: 1))
        #expect(backend.releases == [seat])

        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .stopped)
    }

    @Test func stopLatchesUntilTheHostResumes() async throws {
        let backend = FakeBackend(.accessibility)
        let h = try Harness([backend])
        let seat = try await h.seat()
        try await h.stop()
        try await h.stop()

        #expect(try await h.perform(click, seat).outcome == .stopped(.humanStop, eventsPosted: 0))
        #expect(backend.performCount == 0)
        #expect(try await within { await h.engine.isStopped })
        try await h.resume()
        #expect(try await h.perform(click, seat).outcome == verifiedClick)
    }

    @Test(arguments: [StopCause.macSlept, .screenLocked, .otherUser, .screenLockUnknown, .notResponding])
    func aStopForAnotherCauseIsToldAsThatUntilTheHumanResumes(_ cause: StopCause) async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()
        let action = h.start(click, seat)
        try await wait(backend.started)
        try await within { await h.host.stopAll(for: cause) }
        #expect(try await value(action).outcome == .stopped(cause, eventsPosted: 1))
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.lateError == .stopped)

        try await h.stop()
        #expect(try await h.perform(click, seat).outcome == .stopped(cause, eventsPosted: 0))
        #expect(try await within { await h.host.snapshot() }.stopCause == cause)
        try await h.resume()
        #expect(try await within { await h.host.snapshot() }.stopCause == nil)
    }

    /// The look at the session holds the engine up, as any call into the system can.
    @Test(arguments: [StopCause.humanStop, .macSlept, .screenLocked, .otherUser, .screenLockUnknown, .notResponding])
    func aStopRefusesTheNextEventWhileTheEngineIsStuck(_ cause: StopCause) async throws {
        let backend = GestureBackend(), blocks = Signal(), stuck = Signal(), free = DispatchSemaphore(value: 0)
        let h = try Harness([backend], session: {
            guard blocks.hasFired, !stuck.hasFired else { return nil }
            stuck.fire()
            free.wait()
            return nil
        })
        let seat = try await h.seat(), other = try await h.seat(leasing: Fixture.otherAgentWindow)
        let action = h.start(click, seat)
        try await wait(backend.started)
        blocks.fire()
        let late = h.start(click, other)
        try await wait(stuck)
        let stop = h.host.beginStop(for: cause)
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.lateError == .stopped)
        free.signal()
        #expect(try await value(action).outcome == .stopped(cause, eventsPosted: 1))
        #expect(try await value(late).outcome == .stopped(cause, eventsPosted: 0))
        try await within { await stop.value }
        #expect(try await within { await h.host.snapshot() }.stopEpoch == 1)
        try await h.resume()
        #expect(try await within { await h.host.snapshot() }.isStopped == false)
    }

    /// Nobody told the engine; it finds the locked screen itself, before the action or during its prompt.
    @Test(arguments: [false, true]) func noActionBeginsOnALockedScreen(_ duringThePrompt: Bool) async throws {
        let backend = FakeBackend(.accessibility), locked = Signal()
        let h = try Harness(
            [backend], classifier: FixedRisk(level: .risky), gate: RecordingGate(onDecide: { locked.fire() }),
            session: { locked.hasFired ? .screenLocked : nil }
        )
        let seat = try await h.seat()
        if !duringThePrompt { locked.fire() }
        #expect(try await h.perform(click, seat).outcome == .stopped(.screenLocked, eventsPosted: 0))
        #expect(backend.performCount == 0)
        #expect(try await within { await h.engine.isStopped })
        try await h.resume()
        #expect(try await h.perform(click, seat).outcome == .stopped(.screenLocked, eventsPosted: 0))
    }

    /// What the tools that only read ask before they give anything.
    @Test func theCurrentStopIsFoundWithoutAnyoneTellingIt() async throws {
        let locked = Signal()
        let h = try Harness([FakeBackend(.accessibility)], session: { locked.hasFired ? .screenLocked : nil })
        #expect(try await within { await h.engine.currentStop() } == nil)
        locked.fire()
        #expect(try await within { await h.engine.currentStop() } == .screenLocked)
        #expect(try await within { await h.engine.isStopped })
    }

    @Test func theCurrentStopEndsWithTheResume() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        try await h.stop()
        #expect(try await within { await h.engine.currentStop() } == .humanStop)
        try await h.resume()
        #expect(try await within { await h.engine.currentStop() } == nil)
    }

    @Test func completedGestureInterruptedBeforeReturnSaysItPosted() async throws {
        let backend = GestureBackend(pause: .afterLastEvent)
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        try await h.stop()
        #expect(try await value(action).outcome == .stopped(.humanStop, eventsPosted: 2))
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down", "up"])
    }

    @Test func stopNeverReleasesANewerAction() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let first = h.start(click, seat)
        try await wait(backend.started)
        try await h.stop()
        _ = try await value(first)
        #expect(backend.releases == [seat])

        backend.resume.fire()
        try await wait(backend.finished)
        try await h.resume()
        #expect(try await h.perform(click, seat).outcome == .done(Observation("drop observed")))
        #expect(backend.releases == [seat])
    }

    @Test func disconnectDuringAnActionReleasesOnce() async throws {
        let backend = GestureBackend(.accessibility)
        let idle = FakeBackend(.processEvents)
        let h = try Harness([backend, idle])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        #expect(try await h.close(seat) == .closed(unreleased: []))
        #expect(try await value(action).outcome == .stopped(.seatClosed, eventsPosted: 1))
        #expect(try await h.close(seat) == .alreadyClosed)

        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .deadline)
        #expect(backend.releases == [seat])
        #expect(idle.releases == [seat])
        try await h.lease(Fixture.agentWindow, for: try await h.open())
    }

    @Test func closingTheWindowEndsTheActionOnIt() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        try await h.windowClosed(Fixture.agentWindow)
        #expect(try await value(action).outcome == .stopped(.windowClosed, eventsPosted: 1))
        #expect(backend.releases == [seat])
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .deadline)
    }

    @Test func stopThenCloseReleasesOnStopAndOnClose() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        try await h.stop()
        #expect(try await value(action).outcome == .stopped(.humanStop, eventsPosted: 1))
        #expect(try await h.close(seat) == .closed(unreleased: []))
        #expect(backend.releases == [seat, seat])
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
    }

    @Test func cancellingTheRequestStopsTheAction() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = Task { await h.engine.perform(click, seat: seat) }
        try await wait(backend.started)
        action.cancel()
        #expect(try await within { await action.value }.outcome == .stopped(.cancelled, eventsPosted: 1))
        #expect(backend.releases == [seat])
        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.lateError == .deadline)
    }

    @Test func hungBackendIsBoundedByTheDeadline() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let seat = try await h.seat()

        let action = h.start(click, seat)
        try await wait(backend.started)
        h.clock.advance(by: Fixture.limits.actionTimeout)
        let receipt = try await value(action)
        #expect(receipt.outcome == .uncertain(Observation("backend did not return before the deadline")))
        #expect(receipt.unreleased.isEmpty)
        #expect(backend.releases == [seat])

        backend.resume.fire()
        try await wait(backend.finished)
        #expect(backend.events == ["down"])
        #expect(backend.lateError == .deadline)
        #expect(try await h.perform(click, seat).outcome == .done(Observation("drop observed")))
    }

    /// Rating a target can scroll the page, so nobody may ask about it any more once the screen is locked.
    @Test func nothingIsRatedAfterTheScreenWasLockedDuringAPrompt() async throws {
        let locked = Signal(), backend = FakeBackend(.accessibility)
        let classifier = ScriptedClassifier(level: .risky, labels: ["Delete"])
        let h = try Harness(
            [backend], classifier: classifier, gate: RecordingGate(onDecide: { locked.fire() }), session: { locked.hasFired ? .screenLocked : nil }
        )
        #expect(try await h.perform(click, try await h.seat()).outcome == .stopped(.screenLocked, eventsPosted: 0))
        #expect(classifier.calls == 1 && backend.performCount == 0)
    }

    @Test func cursorStreamReportsTheActionLifecycle() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        let events = h.engine.cursorEvents()
        let seat = try await h.seat()
        let receipt = try await h.perform(click, seat)

        let seen = try await within {
            var seen: [CursorEvent] = []
            for await event in events.map(\.event) {
                seen.append(event)
                if case .finished = event { break }
            }
            return seen
        }
        #expect(seen == [
            .opened(seat), .leased(seat, Fixture.agentWindow),
            .acting(seat, Fixture.agentWindow, .click, click.target, .accessibility), .finished(receipt),
        ])
    }
}
