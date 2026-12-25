import AppKit
import SeatCore
import SystemKit
import Testing
@testable import GuardKit

extension WindowSpot {
    static let start = ProcessStart(seconds: 7, microseconds: 8)

    static func leased(pid: Int32 = 200, window: UInt32 = 10, start: ProcessStart = start) -> WindowSpot {
        WindowSpot(window: SeatCore.WindowRef(pid: pid, windowID: window), start: start, point: CGPoint(x: 12.5, y: 40))
    }
}

/// Built in memory; nobody posts them.
@Suite struct WindowEventTests {
    @Test func pressAndReleaseAndScrollNameTheirWindow() throws {
        let spot = WindowSpot.leased()
        let down = try #require(WindowEvents.leftButton(isDown: true, at: spot))
        let up = try #require(WindowEvents.leftButton(isDown: false, at: spot))
        let scroll = try #require(WindowEvents.scroll(lines: -3, at: spot))
        #expect([down.type, up.type, scroll.type] == [.leftMouseDown, .leftMouseUp, .scrollWheel])
        for event in [down, up, scroll] {
            #expect(NSEvent(cgEvent: event)?.windowNumber == 10)
            #expect(abs(event.location.x - 12.5) <= 1 && abs(event.location.y - 40) <= 1)
            #expect(event.isFromPrivateSource && event.flags.isEmpty)
        }
        #expect(down.getIntegerValueField(.mouseEventClickState) == 1 && up.getIntegerValueField(.mouseEventClickState) == 1)
        #expect(scroll.getDoubleValueField(.scrollWheelEventDeltaAxis1) == -3)
    }

    /// As the guard and the watchdog built it before: the app gets it without a window.
    @Test func anEventOfCoreGraphicsAloneIsNotTakenForOne() {
        let plain = CGEvent.mouse(.leftMouseUp, at: CGPoint(x: 12.5, y: 40))
        plain.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 10)
        plain.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: 10)
        #expect(!WindowEvents.names(plain, .leased()))
    }

    @Test func anEventForAnotherWindowIsNotTakenForThisOne() throws {
        let other = try #require(WindowEvents.leftButton(isDown: true, at: .leased(window: 11)))
        #expect(!WindowEvents.names(other, .leased()))
    }
}

@Suite struct VerifyOnlyTests {
    private let record = Record()
    private let person = FakePerson()
    private let validity = FakeValidity()
    private let clock = FakeClock()

    private func guarded(holds: FakeHolds? = nil, start: ProcessStart? = WindowSpot.start) -> VerifyOnlyGuard {
        VerifyOnlyGuard(
            person: person, hands: FakeProcessHands(record, start: start), holds: holds ?? FakeHolds(record), clock: clock
        )
    }

    /// One click, with `between` after the engine has said yes.
    private func click(_ verify: VerifyOnlyGuard, at spot: WindowSpot = .leased(), between: () -> Void = {}) async -> ActionError? {
        do throws(ActionError) {
            let prepared = try await verify.prepareClick(at: spot, validity.permit(.verifyOnly))
            let ticket = try verify.authorize(validity.permit(.verifyOnly), texts: .compared, toPress: true, lookedAt: clock.now)
            between()
            try verify.click(prepared, ticket)
            return nil
        } catch { return error }
    }

    @Test func aClickIsPressedAndLetGoInOneCall() async {
        #expect(await click(guarded()) == nil)
        #expect(record.all == ["will hold button 0", "down button 0 to 200", "up button 0 to 200", "released 1"])
    }

    @Test func aScrollNeedsNoWatchdog() throws {
        let verify = guarded(holds: FakeHolds(record, isAvailable: false, answers: false))
        #expect(!verify.canClick)
        try verify.scroll(lines: 2, at: .leased(), verify.authorize(validity.permit(.verifyOnly), texts: .compared, toPress: true, lookedAt: clock.now))
        #expect(record.all == ["scroll to 200"])
    }

    @Test func withoutTheWatchdogNothingIsPressed() async {
        #expect(await click(guarded(holds: FakeHolds(record, answers: false))) == .notDispatched(.unsupported))
        #expect(record.all == ["will hold button 0"])
    }

    @Test func theWatchdogForgetsAClickThatIsNotMade() async throws {
        let verify = guarded()
        _ = try await verify.prepareClick(at: .leased(), validity.permit(.verifyOnly))
        #expect(record.all == ["will hold button 0", "released 1"])
    }

    /// They drag something in another app meanwhile.
    @Test func whileThePersonHoldsAButtonNothingIsPressedAndAScrollGoesOn() async throws {
        let verify = guarded()
        person.now {
            $0.held = [.left]
            $0.isPressing = true
        }
        #expect(await click(verify) == .notDispatched(.humanPresent))
        #expect(validity.events == 0, "the engine was not even asked")
        try verify.scroll(lines: 2, at: .leased(), verify.authorize(validity.permit(.verifyOnly), texts: .compared, toPress: false, lookedAt: clock.now))
        person.now {
            $0.held = []
            $0.isPressing = false
        }
        #expect(await click(verify) { person.now { $0.isPressing = true } } == .notDispatched(.humanPresent))
        #expect(record.all.filter { $0.contains("to 200") } == ["scroll to 200"])
    }

    @Test func aTicketForAScrollPressesNothing() async throws {
        let verify = guarded(), prepared = try await verify.prepareClick(at: .leased(), validity.permit(.verifyOnly))
        let ticket = try verify.authorize(validity.permit(.verifyOnly), texts: .compared, toPress: false, lookedAt: clock.now)
        var refusal: ActionError?
        do throws(ActionError) { try verify.click(prepared, ticket) } catch { refusal = error }
        #expect(refusal == .notDispatched(.unsupported))
        #expect(record.all.filter { $0.contains("to 200") } == [])
    }

    @Test func whileThePersonHoldsAKeyNothingIsPosted() async throws {
        #expect(await click(guarded()) == nil)
        for isPressing in [true, nil] {
            person.now { $0.isPressingKey = isPressing }
            #expect(await click(guarded()) == .notDispatched(.humanPresent))
        }
        person.now { $0.isPressingKey = false }
        #expect(await click(guarded()) { person.now { $0.isPressingKey = true } } == .notDispatched(.humanPresent))
        #expect(record.all.filter { $0.contains("to 200") } == ["down button 0 to 200", "up button 0 to 200"])
    }

    @Test(arguments: [true, false]) func nothingIsPostedAfterAStop(isAnnounced: Bool) async {
        let error = await click(guarded()) { isAnnounced ? validity.stop() : validity.stopUnannounced() }
        #expect(error == .stopped)
        #expect(record.all == ["will hold button 0", "released 1"])
    }

    @Test func aTicketDoesNotOutliveTheMoment() async {
        #expect(await click(guarded()) { clock.advance(by: EventTicket.life) } == .notDispatched(.surroundingsChanged))
        #expect(record.all == ["will hold button 0", "released 1"])
    }

    /// The engine is not even asked, so it can refuse the action instead of calling it uncertain.
    @Test func aLookThatIsTooOldGetsNoTicket() {
        let looked = clock.now
        clock.advance(by: EventTicket.life)
        #expect(throws: ActionError.notDispatched(.surroundingsChanged)) {
            _ = try guarded().authorize(validity.permit(.verifyOnly), texts: .compared, toPress: true, lookedAt: looked)
        }
        #expect(validity.events == 0)
    }

    @Test func onlyTheLeasedWindowOfTheSameProcessIsReached() async {
        #expect(await click(guarded(), at: .leased(window: 11)) == .notDispatched(.leaseLost))
        #expect(await click(guarded(), at: .leased(pid: 201)) == .notDispatched(.leaseLost))
        for start in [ProcessStart(seconds: 9, microseconds: 9), nil] {
            #expect(await click(guarded(start: start)) == .notDispatched(.staleElement))
        }
        #expect(record.all.filter { $0.contains(" to ") } == [])
    }

    @Test func theBackendAnswersForTheTexts() throws {
        #expect(throws: ActionError.notDispatched(.textsNotCompared)) {
            _ = try guarded().authorize(validity.permit(.verifyOnly, textsMustBeUnchanged: true), texts: .notCompared, toPress: true, lookedAt: clock.now)
        }
        #expect(validity.events == 0)
        _ = try guarded().authorize(validity.permit(.verifyOnly, textsMustBeUnchanged: true), texts: .compared, toPress: true, lookedAt: clock.now)
        #expect(validity.events == 1)
    }

    @Test func theEngineStillDecides() {
        validity.refuse(with: .deadline)
        #expect(throws: ActionError.deadline) { _ = try guarded().authorize(validity.permit(.verifyOnly), texts: .compared, toPress: true, lookedAt: clock.now) }
        for plan in [HumanGuard.Plan.takeOverPointer, .holdKeys(budget: .seconds(1)), .borrowFocus(SeatCore.WindowRef(pid: 1, windowID: 1), budget: .seconds(1))] {
            #expect(throws: ActionError.notDispatched(.unsupported)) { _ = try guarded().authorize(validity.permit(plan), texts: .compared, toPress: true, lookedAt: clock.now) }
        }
    }

    @Test func theWatchdogIsToldHowLongTheActionMayTake() async throws {
        let holds = FakeHolds(record)
        let prepared = try await guarded(holds: holds).prepareClick(at: .leased(), validity.permit(.verifyOnly))
        #expect(holds.limits == [.seconds(11)])
        prepared.hurry()
        #expect(holds.hurries == [.milliseconds(250)])
    }
}
