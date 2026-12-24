import Dispatch
import Foundation
@_spi(PermitMint) import SeatCore
import Synchronization
import Testing
@testable import SeatEngine

/// One press that is held until the test goes on, by a backend that watches its permit.
private final class Gesture: Sendable {
    let began = Signal(), told = Signal(), goOn = Signal(), finished = Signal()
    private let state = Mutex<(check: StopCheck?, error: ActionError?)>((nil, nil))

    var isStopped: Bool { state.withLock { $0.check }?.isStopped ?? false }
    /// Why the event after `goOn` was refused.
    var error: ActionError? { state.withLock { $0.error } }

    func hold(_ permit: borrowing ActionPermit) async throws(ActionError) {
        defer { finished.fire() }
        let check = permit.stopCheck
        state.withLock { $0.check = check }
        let watch = check.whenStopped { [told] in told.fire() }
        defer { watch.end() }
        try permit.authorize(texts: .compared)
        began.fire()
        await goOn.wait()
        do throws(ActionError) { try permit.authorize(texts: .compared) } catch {
            state.withLock { $0.error = error }
            throw error
        }
    }
}

private final class WatchingBackend: InputBackend {
    let kind = BackendKind.cdp
    private let gestures = Mutex<[SeatID: Gesture]>([:])

    func gesture(of seat: SeatID) -> Gesture {
        let gesture = Gesture()
        gestures.withLock { $0[seat] = gesture }
        return gesture
    }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        let seat = permit.seat
        try await gestures.withLock { $0[seat] }?.hold(permit)
        return Delivery(proof: .verified(Observation("released")), guardReport: .clean)
    }

    func releaseAll(seat: SeatID) async {}
}

@Suite struct StopPermitTests {
    enum End: CaseIterable {
        case stop, sleep, lock, otherUser, quit, seatClosed, windowClosed, leaseDenied

        var cause: StopCause {
            switch self {
            case .stop, .quit: .humanStop
            case .sleep: .macSlept
            case .lock: .screenLocked
            case .otherUser: .otherUser
            case .seatClosed: .seatClosed
            case .windowClosed: .windowClosed
            case .leaseDenied: .leaseDenied
            }
        }

        func begin(_ host: SeatHost, _ seat: SeatID) -> Task<Void, Never> {
            switch self {
            case .stop, .sleep, .lock, .otherUser: host.beginStop(for: cause)
            case .quit: Task { await host.releaseAtOnce() }
            case .seatClosed: Task { _ = await host.engine.closeSeat(seat) }
            case .windowClosed: Task { await host.engine.windowClosed(Fixture.agentWindow) }
            case .leaseDenied: Task { _ = await host.endLeaseIfDenied(Fixture.candidate(Fixture.agentWindow, nil)) }
            }
        }
    }

    /// Two seats hold a button, and a third one keeps the engine busy in a call that does not return.
    @Test(arguments: End.allCases) func whoeverHoldsInputIsToldWhileTheEngineIsStuck(_ end: End) async throws {
        let backend = WatchingBackend(), blocks = Signal(), stuck = Signal(), free = DispatchSemaphore(value: 0)
        let h = try Harness([backend], session: {
            guard blocks.hasFired, !stuck.hasFired else { return nil }
            stuck.fire()
            free.wait()
            return nil
        })
        let seat = try await h.seat(), other = try await h.seat(leasing: Fixture.otherAgentWindow)
        let third = try await h.seat(leasing: WindowRef(pid: 201, windowID: 12))
        let held = backend.gesture(of: seat), otherHeld = backend.gesture(of: other)
        let action = h.start(Fixture.click, seat), otherAction = h.start(Fixture.click, other)
        try await wait(held.began)
        try await wait(otherHeld.began)
        #expect(!held.isStopped && !held.told.hasFired)
        blocks.fire()
        let late = h.start(Fixture.click, third)
        try await wait(stuck)

        let endsEveryone = end.cause.isForEveryone
        let ending = end.begin(h.host, seat)
        // Nothing has to be waited for after `beginStop`.
        if endsEveryone, end != .quit { #expect(held.told.hasFired && otherHeld.told.hasFired) }
        try await wait(held.told)
        if endsEveryone { try await wait(otherHeld.told) }
        #expect(held.isStopped)
        #expect(otherHeld.isStopped == endsEveryone && otherHeld.told.hasFired == endsEveryone)
        held.goOn.fire()
        try await wait(held.finished)
        #expect(held.error == (endsEveryone ? .stopped : .deadline))

        free.signal()
        otherHeld.goOn.fire()
        #expect(try await value(action).outcome == .stopped(end.cause, eventsPosted: 1))
        let expected: ActionReceipt.Outcome = endsEveryone
            ? .stopped(end.cause, eventsPosted: 1) : .done(Observation("released"))
        #expect(try await value(otherAction).outcome == expected)
        _ = try await value(late)
        try await within { await ending.value }
    }

    @Test func aPermitStaysVoidAfterTheEngineWasResumed() async throws {
        let backend = WatchingBackend(), h = try Harness([backend])
        let seat = try await h.seat(), old = backend.gesture(of: seat)
        let action = h.start(Fixture.click, seat)
        try await wait(old.began)
        try await h.stop()
        try await h.resume()
        #expect(try await value(action).outcome == .stopped(.humanStop, eventsPosted: 1))
        let next = backend.gesture(of: seat), second = h.start(Fixture.click, seat)
        try await wait(next.began)
        #expect(old.isStopped && !next.isStopped)
        old.goOn.fire()
        try await wait(old.finished)
        #expect(old.error == .stopped)
        next.goOn.fire()
        #expect(try await value(second).outcome == .done(Observation("released")))
        // An action that is over has no permit either, and nobody is told of that as of a stop.
        #expect(next.isStopped && !next.told.hasFired)
    }

    /// The resume was sent before the stop and reaches the engine after it.
    @Test func aResumeThatIsLateDoesNotUndoAStop() async throws {
        let backend = FakeBackend(.cdp), h = try Harness([backend]), seat = try await h.seat()
        try await h.stop()
        let decided = try await within { await h.host.snapshot() }.stopEpoch
        try await h.stop()
        try await within { await h.host.resume(since: decided) }
        #expect(try await within { await h.host.snapshot() }.isStopped)
        #expect(try await h.perform(Fixture.click, seat).outcome == .stopped(.humanStop, eventsPosted: 0))
        try await within { await h.host.resume(since: decided + 1) }
        #expect(try await h.perform(Fixture.click, seat).outcome == Fixture.verifiedClick)
    }

    /// The person stops, then the screen locks. Permits, the source for the display and the snapshot say the same.
    @Test func everybodyIsToldTheFirstCause() async throws {
        let h = try Harness([]), stop = await h.engine.stopEpoch, round = Round(stop)
        let first = stop.request(.humanStop), second = stop.request(.screenLocked)
        #expect(round.validity.cause == .humanStop)
        #expect(h.host.unseenStop(since: 0) == .humanStop)
        // The news arrives in the wrong order.
        try await within { await h.engine.stop(for: .screenLocked, epoch: second) }
        #expect(try await within { await h.host.snapshot() }.stopCause == .humanStop)
        #expect(h.host.unseenStop(since: first) == .humanStop)
        try await within { await h.engine.stop(for: .humanStop, epoch: first) }
        try await h.resume()
        #expect(h.host.unseenStop(since: 0) == nil)
        _ = stop.request(.macSlept)
        #expect(h.host.unseenStop(since: second) == .macSlept)
    }

    @Test func anActionThatIsOverIsForgotten() async throws {
        let backend = GestureBackend(), h = try Harness([backend]), seat = try await h.seat()
        let action = h.start(Fixture.click, seat)
        try await wait(backend.started)
        #expect(await !h.engine.stopEpoch.running.isEmpty)
        backend.resume.fire()
        _ = try await value(action)
        #expect(await h.engine.stopEpoch.running.isEmpty)
    }

    /// Its news has not reached the engine yet, but nobody can act any more.
    @Test func aSnapshotShowsAStopThatIsOnItsWay() async throws {
        let h = try Harness([])
        #expect(h.host.unseenStop(since: 0) == nil)
        let epoch = await h.engine.stopEpoch.request(.macSlept)
        #expect(h.host.unseenStop(since: 0) == .macSlept)
        let now = try await within { await h.host.snapshot() }
        #expect(now.isStopped && now.stopCause == .macSlept && now.stopEpoch == epoch)
        #expect(h.host.unseenStop(since: now.stopEpoch) == nil)
    }

    @Test func everyPermitIsVoidBeforeAnybodyIsTold() {
        let stop = StopEpoch(), rounds = (0..<4).map { _ in Round(stop) }, seenVoid = Mutex<[Bool]>([])
        let checks = rounds.map { $0.permit().stopCheck }
        let watches = checks.map { $0.whenStopped { seenVoid.withLock { $0.append(checks.allSatisfy(\.isStopped)) } } }
        stop.running.endAll(for: .humanStop)
        #expect(seenVoid.withLock { $0 } == [true, true, true, true])
        withExtendedLifetime(watches) {}
    }

    /// The stop runs on another thread while one thread starts the action, watches it and posts.
    @Test func aStopAndAnEventInEveryOrder() {
        for _ in 0..<1000 {
            let stop = StopEpoch(), round = Round(stop, isRunning: false)
            let told = Mutex(0), hasReturned = Atomic(false), joined = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                _ = stop.request(.humanStop)
                hasReturned.store(true, ordering: .releasing)
                joined.signal()
            }
            stop.running.add(round.validity, seat: Round.seat, window: Fixture.agentWindow)
            let permit = round.permit(), watch = permit.stopCheck.whenStopped { told.withLock { $0 += 1 } }
            var events = 0, eventsAfterTheStop = 0
            while true {
                let isAfter = hasReturned.load(ordering: .acquiring)
                do { try permit.authorize(texts: .compared) } catch { break }
                events += 1
                if isAfter { eventsAfterTheStop += 1 }
            }
            joined.wait()
            #expect(eventsAfterTheStop == 0)
            #expect(told.withLock { $0 } == 1)
            #expect(round.validity.eventsPosted == events)
            #expect(permit.stopCheck.isStopped)
            withExtendedLifetime(watch) {}
        }
    }
}

/// An action without an engine around it.
private struct Round {
    static let seat = SeatID(slot: 0, serial: 1)
    let validity: ActionValidity

    init(_ stop: StopEpoch, isRunning: Bool = true) {
        let focus = FakeFocus(Fixture.humanWindow)
        validity = ActionValidity(stop: stop, epoch: stop.current, clock: FakeClock(), focus: focus, window: Fixture.agentWindow)
        validity.arm(since: focus.trail(since: nil).mark) { _ in true }
        if isRunning { stop.running.add(validity, seat: Self.seat, window: Fixture.agentWindow) }
    }

    func permit() -> ActionPermit {
        ActionPermit(
            seat: Self.seat, window: Fixture.agentWindow, guardPlan: .verifyOnly, epoch: validity.epoch,
            deadline: Moment(sinceOrigin: .seconds(5)), textsMustBeUnchanged: false, validity: validity
        )
    }
}
