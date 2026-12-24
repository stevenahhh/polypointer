import SeatCore
import Synchronization
import Testing
@testable import SeatEngine

private let click = Fixture.click

@Suite struct Snapshots {
    private func snapshot(_ h: Harness) async throws -> EngineSnapshot { try await within { await h.host.snapshot() } }

    @Test func newEngineHasNothingToShow() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        #expect(try await snapshot(h) == EngineSnapshot(position: 0, isStopped: false, stopEpoch: 0, seats: [], stuckInput: [:]))
    }

    @Test func seatsShowTheirLeaseAndRunningAction() async throws {
        let backend = GestureBackend()
        let h = try Harness([backend])
        let first = try await h.seat()
        let second = try await h.open()
        let action = h.start(click, first)
        try await wait(backend.started)
        #expect(try await snapshot(h).seats == [
            .init(id: first, lease: Fixture.agentWindow, runningAction: .click),
            .init(id: second, lease: nil, runningAction: nil),
        ])

        backend.resume.fire()
        _ = try await value(action)
        #expect(try await snapshot(h).seats.first == .init(id: first, lease: Fixture.agentWindow, runningAction: nil))
        _ = try await h.close(first)
        #expect(try await snapshot(h).seats.map(\.id) == [second])
    }

    @Test func stopStateKeepsItsEpochAfterAResume() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        try await h.stop()
        var now = try await snapshot(h)
        #expect(now.isStopped && now.stopEpoch == 1)
        try await h.resume()
        now = try await snapshot(h)
        #expect(!now.isStopped && now.stopEpoch == 1)
    }

    @Test func stuckInputIsShownFromTheFailedReleaseUntilTheWindowCloses() async throws {
        let backend = GestureBackend(releaseGate: Signal())
        let h = try Harness([backend])
        let seat = try await h.seat()
        let action = h.start(click, seat)
        try await wait(backend.started)
        h.clock.advance(by: Fixture.limits.actionTimeout)
        try await wait(backend.releaseEntered)
        #expect(try await snapshot(h).stuckInput == [:])
        h.clock.advance(by: Fixture.limits.releaseTimeout)
        _ = try await value(action)
        #expect(try await snapshot(h).stuckInput == [Fixture.agentWindow: [.cdp]], "the seat still holds the window")

        try await h.lease(Fixture.otherAgentWindow, for: seat)
        #expect(try await snapshot(h).stuckInput == [Fixture.agentWindow: [.cdp]])
        try await h.windowClosed(Fixture.agentWindow)
        #expect(try await snapshot(h).stuckInput == [:])
    }

    @Test func positionSeparatesOlderFromNewerEvents() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        let events = h.engine.cursorEvents()
        let seat = try await h.open()
        let taken = try await snapshot(h)
        try await h.lease(Fixture.agentWindow, for: seat)
        try await h.stop()
        let updates = try await within {
            var updates: [CursorUpdate] = []
            for await update in events {
                updates.append(update)
                if case .stopped = update.event { break }
            }
            return updates
        }
        #expect(updates.filter { $0.position <= taken.position }.map(\.event) == [.opened(seat)])
        #expect(updates.filter { $0.position > taken.position }.map(\.event) == [
            .leased(seat, Fixture.agentWindow), .stopped(epoch: 1),
        ])
        #expect(updates.map(\.position) == [1, 2, 3])
    }

    @Test func lostEventsLeaveAGapInThePositions() async throws {
        let h = try Harness([FakeBackend(.accessibility)])
        let events = h.engine.cursorEvents()
        for _ in 0..<200 {
            try await h.stop()
            try await h.resume()
        }
        let oldest = try await within { await events.first { _ in true } }
        #expect(try #require(oldest).position > 1)
        #expect(try await snapshot(h).position == 400)
    }
}

/// A backend that was refused an event and reports success all the same.
@Suite struct HiddenRefusals {
    /// Posts `posted` events, lets `change` happen, hides the refusal of one more and claims success.
    private func hiding(posted: Int = 1, _ change: @escaping @Sendable () -> Void) -> Script {
        { _, permit throws(ActionError) in
            for _ in 0..<posted { try permit.authorize() }
            change()
            do throws(ActionError) { try permit.authorize() } catch {}
            return Delivery(proof: .verified(Observation("claimed")), guardReport: .clean)
        }
    }

    @Test(arguments: [
        (HumanFocus.window(Fixture.agentWindow), StopCause.humanTookFocus, 1),
        (.window(Fixture.agentWindow), .humanTookFocus, 0),
        (.unknown(frontApp: nil), .humanFocusUnknown, 1),
    ])
    func focusLossIsReportedAsStopped(_ place: HumanFocus, _ cause: StopCause, _ posted: Int) async throws {
        let focus = FakeFocus(Fixture.humanWindow)
        let liar = FakeBackend(.cdp, script: hiding(posted: posted) {
            focus.set(place)
            focus.set(Fixture.humanWindow)
        })
        let next = FakeBackend(.accessibility)
        let h = try Harness([liar, next], focus: focus)
        let seat = try await h.seat()

        let receipt = try await h.perform(click, seat)
        #expect(receipt.outcome == .stopped(cause, eventsPosted: posted))
        #expect(receipt.backend == .cdp)
        #expect(liar.releases == [seat])
        #expect(next.performCount == 0)
    }

    @Test func passedDeadlineIsUncertain() async throws {
        let clock = FakeClock()
        let liar = FakeBackend(.cdp, script: hiding { clock.advance(by: Fixture.limits.actionTimeout) })
        let next = FakeBackend(.accessibility)
        let h = try Harness([liar, next], clock: clock)
        let seat = try await h.seat()

        let receipt = try await h.perform(click, seat)
        guard case .uncertain = receipt.outcome else {
            Issue.record("\(receipt.outcome)")
            return
        }
        #expect(liar.releases == [seat])
        #expect(next.performCount == 0)
    }

    @Test func refusalOfAnEarlierBackendDoesNotCount() async throws {
        let focus = FakeFocus(Fixture.humanWindow)
        let honest = FakeBackend(.cdp) { _, permit throws(ActionError) in
            focus.set(Fixture.agentWindow)
            focus.set(Fixture.humanWindow)
            do throws(ActionError) { try permit.authorize() } catch { throw .notDispatched(.unsupported) }
            throw .stopped
        }
        let h = try Harness([honest, FakeBackend(.accessibility)], focus: focus)

        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .done(Observation("element state changed")))
        #expect(receipt.backend == .accessibility)
    }

    /// The second backend stops by itself, so only a focus loss left over from the first one could
    /// make the receipt blame the human.
    @Test func focusLossOfAnEarlierBackendIsNotReported() async throws {
        let focus = FakeFocus(Fixture.humanWindow)
        let honest = FakeBackend(.cdp) { _, permit throws(ActionError) in
            focus.set(Fixture.agentWindow)
            focus.set(Fixture.humanWindow)
            do throws(ActionError) { try permit.authorize() } catch {}
            throw .notDispatched(.unsupported)
        }
        let second = FakeBackend(.accessibility, script: FakeBackend.failingAfterDispatch(.stopped))
        let h = try Harness([honest, second], focus: focus)

        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .uncertain(Observation("backend stopped by itself")))
        #expect(receipt.backend == .accessibility)
    }

    @Test func stoppedAfterAPassedDeadlineIsNotAStopOfTheHuman() async throws {
        let clock = FakeClock()
        let backend = FakeBackend(.cdp) { _, permit throws(ActionError) in
            try permit.authorize()
            clock.advance(by: Fixture.limits.actionTimeout)
            do throws(ActionError) { try permit.authorize() } catch { throw .stopped }
            throw .dispatchedUnverified(Observation("not refused"))
        }
        let h = try Harness([backend], clock: clock)
        guard case .uncertain = try await h.perform(click, try await h.seat()).outcome else {
            Issue.record("the deadline passed, nobody stopped it")
            return
        }
    }

    /// The guard policy refuses the plan once after the human moved, then allows it again.
    @Test func refusalStandsWhenThePolicyChangesItsMind() async throws {
        final class Fickle: GuardPolicy {
            private let calls = Mutex(0)

            func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? {
                let call = calls.withLock { calls in
                    calls += 1
                    return calls
                }
                return call == 2 ? nil : .verifyOnly
            }
        }
        let focus = FakeFocus(Fixture.humanWindow)
        let second = Mutex<ActionError?>(nil)
        let backend = FakeBackend(.cdp) { _, permit throws(ActionError) in
            try permit.authorize()
            focus.set(Fixture.otherAgentWindow)
            do throws(ActionError) { try permit.authorize() } catch {}
            do throws(ActionError) { try permit.authorize() } catch { second.withLock { $0 = error } }
            throw .stopped
        }
        let h = try Harness([backend], focus: focus, guardPolicy: Fickle())

        let receipt = try await h.perform(click, try await h.seat())
        #expect(receipt.outcome == .stopped(.humanTookFocus, eventsPosted: 1))
        #expect(second.withLock { $0 } == .stopped)
    }

    /// A close can reach the permit before it reaches the engine. Then the backend reports a passed
    /// deadline, and the engine must see that an interruption may be behind it.
    @Test func onlyAnAnswerThatThePermitCausedGivesWayToTheInterruption() {
        let success = Result<Delivery, ActionError>.success(Delivery(proof: .verified(Observation("seen")), guardReport: .clean))
        for cut in [ActionError.deadline, .stopped] {
            #expect(SeatEngine.cutCause(.failure(cut), interrupted: .seatClosed, focusLoss: .humanTookFocus) == .seatClosed)
            #expect(SeatEngine.cutCause(.failure(cut), interrupted: nil, focusLoss: .humanTookFocus) == .humanTookFocus)
            #expect(SeatEngine.cutCause(.failure(cut), interrupted: nil, focusLoss: nil) == nil)
        }
        for own in [success, .failure(.notDispatched(.unsupported)), .failure(.dispatchedUnverified(Observation("seen")))] {
            #expect(SeatEngine.cutCause(own, interrupted: .seatClosed, focusLoss: .humanTookFocus) == nil)
        }
        #expect(SeatEngine.believed(success, refusal: nil) == success)
        #expect(SeatEngine.believed(success, refusal: .deadline) == .failure(.deadline))
        #expect(SeatEngine.believed(.failure(.stopped), refusal: .deadline) == .failure(.deadline))
    }

    /// The engine hears of a stop, a close or the deadline in more than one way at once, so what the
    /// permit itself remembers is checked here.
    @Test func permitRemembersWhyItRefused() throws {
        func refusal(_ change: (StopEpoch, FakeClock, ActionValidity) -> Void) -> ActionError? {
            let stop = StopEpoch(), clock = FakeClock()
            let validity = ActionValidity(
                stop: stop, epoch: 0, clock: clock, focus: FakeFocus(Fixture.humanWindow), window: Fixture.agentWindow)
            validity.arm(since: FakeFocus(Fixture.humanWindow).trail(since: nil).mark) { _ in true }
            change(stop, clock, validity)
            if validity.currentEpoch == 0 { try? validity.authorizeEvent(deadline: Moment(sinceOrigin: .seconds(1))) }
            return validity.refusal
        }
        #expect(refusal { _, _, _ in } == nil)
        #expect(refusal { stop, _, _ in stop.advance() } == .stopped)
        #expect(refusal { _, clock, _ in clock.advance(by: .seconds(1)) } == .deadline)
        #expect(refusal { _, _, validity in validity.seal(.deadline) } == .deadline)
    }
}
