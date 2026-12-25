import CoreGraphics
import SeatCore
import Testing
@testable import GuardKit

@Suite struct VerifyOnlyTests {
    private let person = FakePerson()
    private let validity = FakeValidity()
    private let hands = FakeProcessHands()
    private let clock = FakeClock()

    private var verify: VerifyOnlyGuard { VerifyOnlyGuard(person: person, hands: hands, clock: clock) }

    private func authorize(_ plan: HumanGuard.Plan = .verifyOnly) throws(ActionError) {
        _ = try verify.authorize(validity.permit(plan), texts: .compared)
    }

    @Test func handsThatPressSomethingOrAreNotKnownRefuse() throws {
        try authorize()
        #expect(validity.events == 1)
        for pressing in [true, nil] {
            person.now { $0.isPressing = pressing }
            #expect(throws: ActionError.notDispatched(.humanPresent)) { try authorize() }
        }
        #expect(validity.events == 1, "the engine was not even asked")
        person.now { $0.isPressing = false }
        try authorize()
        #expect(validity.events == 2)
    }

    @Test func theBackendAnswersForTheTexts() throws {
        #expect(throws: ActionError.notDispatched(.textsNotCompared)) {
            _ = try verify.authorize(validity.permit(.verifyOnly, textsMustBeUnchanged: true), texts: .notCompared)
        }
        #expect(validity.events == 0)
        _ = try verify.authorize(validity.permit(.verifyOnly, textsMustBeUnchanged: true), texts: .compared)
        #expect(validity.events == 1)
    }

    @Test func theEngineStillDecides() {
        validity.refuse(with: .deadline)
        #expect(throws: ActionError.deadline) { try authorize() }
        validity.stop()
        #expect(throws: ActionError.stopped) { try authorize() }
    }

    @Test(arguments: [
        HumanGuard.Plan.takeOverPointer, .holdKeys(budget: .seconds(1)),
        .borrowFocus(WindowRef(pid: 1, windowID: 1), budget: .seconds(1)),
    ])
    func noOtherPlanPassesHere(_ plan: HumanGuard.Plan) {
        #expect(throws: ActionError.notDispatched(.unsupported)) { try authorize(plan) }
        #expect(validity.events == 0)
    }

    /// Posts with one ticket, after `between`.
    private func post(_ event: CGEvent, hold: HoldID? = nil, between: () -> Void = {}) -> ActionError? {
        do throws(ActionError) {
            let ticket = try verify.authorize(validity.permit(.verifyOnly), texts: .compared, hold: hold)
            between()
            try verify.post(event, ticket)
            return nil
        } catch { return error }
    }

    @Test func aTicketPostsToTheLeasedProcess() {
        #expect(post(.move) == nil)
        #expect(hands.record.all == ["move to 200"])
    }

    @Test func aTicketDoesNotOutliveTheMoment() {
        #expect(post(.move) { clock.advance(by: EventTicket.life) } == .notDispatched(.humanPresent))
        #expect(post(.move) { person.now { $0.isPressing = true } } == .notDispatched(.humanPresent))
        #expect(hands.record.all == [])
    }

    @Test(arguments: [true, false]) func aTicketIsVoidAfterAStop(isAnnounced: Bool) {
        let error = post(.leftDown, hold: HoldID(number: 1)) { isAnnounced ? validity.stop() : validity.stopUnannounced() }
        #expect(error == .stopped)
        #expect(hands.record.all == [])
    }

    @Test func whatThePersonHoldsIsLeftToThem() {
        person.now { $0.held = [.left] }
        verify.letGo(.left, in: .session)
        #expect(hands.record.all == [])
    }

    @Test func onlyWhatIsOnTheListIsPosted() {
        for type: UInt32 in [23, 24, 29, 32, 40] { #expect(post(.typed(type)) == .notDispatched(.unsupported), "type \(type)") }
        #expect(post(.scroll) == nil)
        #expect(hands.record.all == ["scroll to 200"])
    }

    @Test func aPressNeedsTheWatchdogAndIsNeverTakenForAMovement() {
        let refused: [CGEvent] = [
            .leftDown, .leftUp, .key(7, isDown: true), .key(7, isDown: false), .key(56, isDown: true),
            .mouse(.mouseMoved, from: .hidSystemState),
        ]
        for event in refused { #expect(post(event) == .notDispatched(.unsupported)) }
        #expect(hands.record.all == [])
        #expect(post(.leftDown, hold: HoldID(number: 1)) == nil)
        verify.letGo(.left, in: .session)
        #expect(hands.record.all == ["down button 0 to 200", "up button 0"])
    }
}

@Suite struct EventKindTests {
    @Test func theEventItselfSaysWhatItPresses() {
        #expect(CGEvent.leftDown.kind == .press(.left))
        #expect(CGEvent.leftUp.kind == .release(.left))
        #expect(CGEvent.key(7, isDown: true).kind == .press(.key(code: 7, flags: 0)))
        #expect(CGEvent.key(7, isDown: false).kind == .release(.key(code: 7, flags: 0)))
        #expect(CGEvent.key(56, isDown: true).kind == .press(.shift))
        #expect(CGEvent.key(56, isDown: false).kind == .release(.shift))
        #expect(CGEvent.drag.kind == .move)
    }

    @Test func onlyAPrivateSourceLeavesTheHardwareAlone() {
        #expect(CGEvent.move.isFromPrivateSource)
        for state in [CGEventSourceStateID.hidSystemState, .combinedSessionState] {
            #expect(!CGEvent.mouse(.mouseMoved, from: state).isFromPrivateSource)
        }
    }
}
