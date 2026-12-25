import CoreGraphics
import Dispatch
import SeatCore
import Testing
@testable import GuardKit

@Suite struct GuardPolicyTests {
    private let context = OfferContext(
        seat: FakeValidity.seat, window: WindowRef(pid: 200, windowID: 10), proximity: .otherApp
    )

    @Test func onlyWhatDisturbsNothingOrTakesTheCursorGetsAPlan() {
        let policy = HumanGuardPolicy()
        #expect(policy.plan(for: Offer(), context: context) == .verifyOnly)
        #expect(policy.plan(for: Offer(disturbances: [.systemCursor]), context: context) == .takeOverPointer)
        #expect(policy.plan(for: Offer(disturbances: Set(Disturbance.allCases)), context: context) == .takeOverPointer)
        for disturbance in Disturbance.allCases where disturbance != .systemCursor {
            #expect(policy.plan(for: Offer(disturbances: [disturbance]), context: context) == nil)
        }
    }
}

@Suite(.timeLimit(.minutes(1))) struct PointerTakeoverTests {
    private let record = Record()
    private let person = FakePerson()
    private let validity = FakeValidity()
    private let monitor = FakeMonitor()
    private let focus = FakeFocus()
    private let target = FakeTarget()
    private let clock = FakeClock()

    private func takeover(
        holds: FakeHolds? = nil, monitor: FakeMonitor? = nil, hands: FakeHands? = nil, focus: FakeFocus? = nil,
        releaseLimit: DispatchTimeInterval = .seconds(5)
    ) -> PointerTakeover {
        PointerTakeover(
            hands: hands ?? FakeHands(record), person: person, monitor: monitor ?? self.monitor, holds: holds ?? FakeHolds(record),
            focus: focus ?? self.focus, target: target, clock: clock, releaseLimit: releaseLimit,
            isReleaseAfterDeathShown: true
        )
    }

    private typealias Body = @Sendable (PointerGesture, borrowing ActionPermit) async throws(ActionError) -> Void

    /// Moves, presses, moves, does `middle`, moves and lets go.
    private func drag(_ middle: @escaping Body = { _, _ in }) -> Body {
        { gesture, permit throws(ActionError) in
            try gesture.post(permit, texts: .compared, .move)
            try await gesture.press(.left, permit, texts: .compared, .leftDown)
            try gesture.post(permit, texts: .compared, .drag)
            try await middle(gesture, permit)
            try gesture.post(permit, texts: .compared, .late)
            gesture.letGo(.left)
        }
    }

    private func run(
        _ takeover: PointerTakeover, _ body: @escaping Body, plan: HumanGuard.Plan = .takeOverPointer
    ) async -> Result<HumanGuard.Report, ActionError> {
        do throws(ActionError) { return .success(try await takeover.run(validity.permit(plan), body).1) } catch { return .failure(error) }
    }

    private let untilTheDrag = ["move", "will hold button 0", "down button 0", "drag"]
    private let undone = ["up button 0", "cursor 100,200", "released 1"]

    @Test func aGestureTellsTheWatchdogFirstAndReturnsTheCursor() async {
        let holds = FakeHolds(record)
        #expect(await run(takeover(holds: holds), drag()) == .success(.restored))
        #expect(record.all == untilTheDrag + ["late", "up button 0", "released 1", "cursor 100,200"])
        #expect(holds.limits == [.milliseconds(450)], "a little longer than a click may take, not the action")
        #expect(!focus.isRunning && !monitor.isWatching)
    }

    @Test func whatStaysChangedIsReported() async {
        let left = await run(takeover(hands: FakeHands(record, canReturn: false), focus: FakeFocus(stays: false)), drag())
        #expect(left == .success(.violated([.systemCursor, .keyWindow])))
    }

    @Test(arguments: [PersonSignal.input, .lost])
    func inputOfThePersonEndsItAtOnce(_ signal: PersonSignal) async throws {
        let hands = FakeHands(record)
        let result = await run(takeover(hands: hands), drag { [monitor, focus, record, untilTheDrag, undone] _, _ in
            monitor.send(signal)
            // Everything is undone while the gesture still runs and has not noticed.
            await hands.returned.wait()
            #expect(!focus.isRunning, "where the person goes now is seen")
            #expect(record.all.starts(with: untilTheDrag + undone.dropLast()))
        })
        #expect(record.all == untilTheDrag + undone)
        guard case .failure(.dispatchedUnverified) = result else { return #expect(Bool(false), "\(result)") }
        #expect(!focus.isRunning && !monitor.isWatching)
    }

    /// The backend answers for the texts around the target, and the gesture only passes that on.
    @Test(arguments: [TextsLook.compared, .notCompared]) func aGestureHandsTheAnswerAboutTheTextsToThePermit(texts: TextsLook) async throws {
        let refusal = texts == .compared ? nil : ActionError.notDispatched(.textsNotCompared)
        _ = try await takeover().run(validity.permit(.takeOverPointer, textsMustBeUnchanged: true)) { gesture, permit throws(ActionError) in
            do throws(ActionError) {
                try gesture.post(permit, texts: texts, .move)
                #expect(refusal == nil)
            } catch { #expect(error == refusal) }
            do throws(ActionError) {
                try await gesture.press(.left, permit, texts: texts, .leftDown)
                #expect(refusal == nil)
            } catch { #expect(error == refusal) }
        }
        #expect(validity.events == (refusal == nil ? 2 : 0))
    }

    @Test func aGestureThatClaimsSuccessAfterInputOfThePersonIsNotBelieved() async {
        let result = await run(takeover(), { [monitor] gesture, permit throws(ActionError) in
            try gesture.post(permit, texts: .compared, .move)
            monitor.send(.input)
        })
        guard case .failure(.dispatchedUnverified) = result else { return #expect(Bool(false), "\(result)") }
        #expect(record.all == ["move", "cursor 100,200"])
    }

    @Test func aTapThatDiedSilentlyAndSecureInputEndIt() async {
        for loss in [{ $0.0.goBlind() }, { $0.1.now { $0.isSecureInputOn = true } }] as [@Sendable ((FakeMonitor, FakePerson)) -> Void] {
            let record = Record()
            let takeover = PointerTakeover(
                hands: FakeHands(record), person: person, monitor: monitor, holds: FakeHolds(record), focus: focus, target: target, clock: clock,
                releaseLimit: .seconds(5), isReleaseAfterDeathShown: true
            )
            let result = await run(takeover, { [monitor, person] gesture, permit throws(ActionError) in
                try await gesture.press(.left, permit, texts: .compared, .leftDown)
                loss((monitor, person))
                try gesture.post(permit, texts: .compared, .late)
            })
            #expect(record.all == ["will hold button 0", "down button 0"] + undone)
            guard case .failure(.dispatchedUnverified) = result else { return #expect(Bool(false), "\(result)") }
            person.now { $0.isSecureInputOn = false }
        }
    }

    @Test func theButtonThatThePersonPressesIsLeftToThem() async {
        _ = await run(takeover(), drag { [monitor, person] _, _ in
            person.now { $0.held = [.left] }
            monitor.send(.input)
        })
        #expect(record.all == untilTheDrag + ["released 1"], "and the pointer stays, or her next movement drags")
    }

    @Test func itDoesNotStartWhileThePersonIsBusyOrThatIsNotKnown() async {
        let busy: [(inout FakePerson.Doing) -> Void] = [
            { $0.isPressing = true }, { $0.isPressing = nil }, { $0.isComposing = true }, { $0.isComposing = nil },
        ]
        for change in busy {
            let person = FakePerson()
            person.now(change)
            let takeover = PointerTakeover(
                hands: FakeHands(record), person: person, monitor: monitor, holds: FakeHolds(record), focus: focus, target: target, clock: clock,
                releaseLimit: .seconds(5), isReleaseAfterDeathShown: true
            )
            #expect(await run(takeover, drag()) == .failure(.notDispatched(.humanPresent)))
        }
        #expect(await run(takeover(monitor: FakeMonitor(canSee: false)), drag()) == .failure(.notDispatched(.permissionMissing)))
        #expect(await run(takeover(holds: FakeHolds(record, isAvailable: false)), drag()) == .failure(.notDispatched(.unsupported)))
        for plan in [HumanGuard.Plan.verifyOnly, .holdKeys(budget: .seconds(1))] {
            #expect(await run(takeover(), drag(), plan: plan) == .failure(.notDispatched(.unsupported)))
        }
        #expect(record.all == [] && validity.events == 0 && !focus.isRunning && !monitor.isWatching)
    }

    /// As the app makes it. It is refused before it looks at anything of the person.
    @Test func theProductOffersNoTakeoverUntilAReleaseAfterItsDeathWasSeen() async {
        let product = PointerTakeover(tag: 42, holds: FakeHolds(record), focus: focus, clock: clock)
        #expect(!product.isAvailable && product.unavailability != nil)
        #expect(await run(product, drag()) == .failure(.notDispatched(.unsupported)))
        #expect(record.all == [] && !focus.isRunning)
    }

    @Test func aMainThreadThatHangsMeansNoTakeover() async {
        let wakesUp = Signal()
        person.now { $0.answersAfter = wakesUp }
        async let result = run(takeover(), drag())
        await clock.slept.wait()
        clock.advance(by: PointerTakeover.answerTimeout)
        #expect(await result == .failure(.notDispatched(.humanPresent)))
        #expect(record.all == [] && !focus.isRunning && !monitor.isWatching)
        wakesUp.fire()
    }

    @Test func withoutTheWatchdogNothingIsPressed() async {
        let result = await run(takeover(holds: FakeHolds(record, answers: false)), drag())
        guard case .failure(.dispatchedUnverified) = result else { return #expect(Bool(false), "the move was posted: \(result)") }
        #expect(record.all == ["move", "will hold button 0", "cursor 100,200"])
    }

    @Test func inputWhileTheWatchdogAnswersMeansNothingIsPressed() async {
        let holds = FakeHolds(record)
        holds.whileWaiting.withLock { [monitor] in $0 = { monitor.send(.input) } }
        let result = await run(takeover(holds: holds), { gesture, permit throws(ActionError) in
            try await gesture.press(.left, permit, texts: .compared, .leftDown)
        })
        #expect(result == .failure(.notDispatched(.humanPresent)))
        #expect(record.all == ["will hold button 0", "released 1"])
    }

    @Test func theLossOfTheWatchdogEndsItAtOnce() async {
        let (hands, holds) = (FakeHands(record), FakeHolds(record))
        let result = await run(takeover(holds: holds, hands: hands), drag { [record, untilTheDrag, undone] _, _ in
            holds.lose(isTold: true)
            await hands.returned.wait()
            #expect(record.all.starts(with: untilTheDrag + undone.dropLast()), "while the gesture has not noticed")
        })
        #expect(record.all == untilTheDrag + undone)
        guard case .failure(.dispatchedUnverified) = result else { return #expect(Bool(false), "\(result)") }
    }

    @Test func aLossThatNobodyReportedIsNoticedBeforeTheNextEventAndAtTheEnd() async {
        let holds = FakeHolds(record)
        let result = await run(takeover(holds: holds), drag { _, _ in holds.lose(isTold: false) })
        #expect(record.all == untilTheDrag + undone)
        guard case .failure(.dispatchedUnverified) = result else { return #expect(Bool(false), "\(result)") }

        let (record, late) = (Record(), FakeHolds(Record()))
        let atTheEnd = await run(takeover(holds: late, hands: FakeHands(record)), { gesture, permit throws(ActionError) in
            try gesture.post(permit, texts: .compared, .move)
            late.lose(isTold: false)
        })
        guard case .failure(.dispatchedUnverified) = atTheEnd else { return #expect(Bool(false), "never restored: \(atTheEnd)") }
    }

    @Test func anotherSpaceEndsItAtOnce() async {
        let hands = FakeHands(record)
        let result = await run(takeover(hands: hands), drag { [target, record, untilTheDrag, undone] _, _ in
            target.changeSpace()
            await hands.returned.wait()
            #expect(record.all.starts(with: untilTheDrag + undone.dropLast()), "while the gesture has not noticed")
        })
        #expect(record.all == untilTheDrag + undone)
        guard case .failure(.dispatchedUnverified) = result else { return #expect(Bool(false), "\(result)") }
    }

    @Test func nothingIsPostedIntoAnotherWindow() async {
        let result = await run(takeover(), drag { [target] _, _ in target.cover() })
        #expect(record.all == untilTheDrag + undone)
        guard case .failure(.dispatchedUnverified) = result else { return #expect(Bool(false), "\(result)") }
        let covered = await run(takeover(), { gesture, permit throws(ActionError) in try await gesture.press(.left, permit, texts: .compared, .leftDown) })
        #expect(covered == .failure(.notDispatched(.surroundingsChanged)))
        let onItsWay = await run(takeover(), { gesture, permit throws(ActionError) in try gesture.post(permit, texts: .compared, .move) })
        #expect(onItsWay == .success(.restored), "a movement with nothing held may cross other windows")
    }

    @Test func whatIsDroppedInAnotherWindowIsNoSuccess() async {
        let result = await run(takeover(), { [target] gesture, permit throws(ActionError) in
            try await gesture.press(.left, permit, texts: .compared, .leftDown)
            target.cover()
            gesture.letGo(.left)
        })
        #expect(record.all.filter { $0 == "up button 0" }.count == 1)
        guard case .failure(.dispatchedUnverified) = result else { return #expect(Bool(false), "\(result)") }
    }

    @Test func noEventOfAnotherKindGetsThrough() async {
        for event in [{ .leftDown }, { .leftUp }, { .mouse(.mouseMoved, from: .hidSystemState) }] as [@Sendable () -> CGEvent] {
            let result = await run(takeover(), { gesture, permit throws(ActionError) in try gesture.post(permit, texts: .compared, event()) })
            #expect(result == .failure(.notDispatched(.unsupported)))
        }
        for event in [{ .move }, { .key(7, isDown: true) }] as [@Sendable () -> CGEvent] {
            let result = await run(takeover(), { gesture, permit throws(ActionError) in try await gesture.press(.left, permit, texts: .compared, event()) })
            #expect(result == .failure(.notDispatched(.unsupported)))
        }
        #expect(record.all == [])
    }

    /// The engine has said yes, and the event is not posted yet.
    @Test func inputDuringTheLastQuestionToTheEngineMeansNothingIsPressed() async {
        validity.whileAuthorizing.withLock { [monitor] in $0 = { monitor.send(.input) } }
        let result = await run(takeover(), { gesture, permit throws(ActionError) in
            try await gesture.press(.left, permit, texts: .compared, .leftDown)
        })
        #expect(result == .failure(.notDispatched(.humanPresent)))
        #expect(record.all == ["will hold button 0", "released 1"])
    }

    @Test func aStopAndADeadlineLetGoAndAreReported() async {
        for refusal in [ActionError.stopped, .deadline] {
            let (record, validity) = (Record(), FakeValidity())
            let takeover = PointerTakeover(
                hands: FakeHands(record), person: person, monitor: monitor, holds: FakeHolds(record), focus: focus, target: target, clock: clock,
                releaseLimit: .seconds(5), isReleaseAfterDeathShown: true
            )
            let result: Result<Void, ActionError>
            do throws(ActionError) {
                _ = try await takeover.run(validity.permit(.takeOverPointer)) { gesture, permit throws(ActionError) in
                    try await gesture.press(.left, permit, texts: .compared, .leftDown)
                    if refusal == .stopped { validity.stop() } else { validity.refuse(with: .deadline) }
                    try gesture.post(permit, texts: .compared, .late)
                }
                result = .success(())
            } catch { result = .failure(error) }
            #expect(throws: refusal) { try result.get() }
            #expect(record.all == ["will hold button 0", "down button 0"] + undone)
        }
    }

    /// The gesture waits between two events, and the engine is stuck.
    @Test func aStopLetsGoWithoutTheEngine() async {
        let (hands, holds, isHanging, wakeUp) = (FakeHands(record), FakeHolds(record), Signal(), Signal())
        let takeover = takeover(holds: holds, hands: hands)
        async let result = run(takeover, drag { _, _ in
            isHanging.fire()
            await wakeUp.wait()
        })
        await isHanging.wait()
        validity.stop()
        #expect(holds.hurries == [.milliseconds(250)], "if this app cannot")
        await hands.returned.wait()
        takeover.releaseAll(seat: FakeValidity.seat)
        #expect(record.all == untilTheDrag + undone, "the engine finds nothing left to do")
        wakeUp.fire()
        #expect(await result == .failure(.stopped))
        #expect(record.all == untilTheDrag + undone)
    }

    @Test func aStopWhileAnEventHangsLeavesTheReleaseToTheWatchdog() async {
        let (hands, holds) = (FakeHands(record), FakeHolds(record))
        hands.hangs.store(true, ordering: .releasing)
        async let result = run(takeover(holds: holds, hands: hands), drag())
        await hands.isHanging.wait()
        validity.stop()
        #expect(record.all == untilTheDrag && holds.hurries == [.milliseconds(250)])
        hands.goesOn.signal()
        #expect(await result == .failure(.stopped))
        #expect(record.all == untilTheDrag + undone)
    }

    /// Between the answer of the engine and the event.
    @Test(arguments: [true, false]) func aStopRightBeforeAPressMeansNothingIsPressed(isAnnounced: Bool) async {
        validity.whileAuthorizing.withLock { [validity] in
            $0 = { isAnnounced ? validity.stop() : validity.stopUnannounced() }
        }
        let result = await run(takeover(), { gesture, permit throws(ActionError) in try await gesture.press(.left, permit, texts: .compared, .leftDown) })
        #expect(result == .failure(.stopped))
        #expect(record.all == ["will hold button 0", "released 1"])
    }

    @Test func aStopLeavesThePersonTheirButton() async {
        let holds = FakeHolds(record)
        _ = await run(takeover(holds: holds), drag { [person, validity] _, _ in
            person.now { $0.held = [.left] }
            validity.stop()
            await holds.released.wait()
        })
        #expect(record.all == untilTheDrag + ["released 1"])
    }

    @Test func releaseAllLetsGoOfAGestureThatHangs() async {
        let (takeover, isHanging, wakeUp) = (takeover(), Signal(), Signal())
        async let result = run(takeover, drag { _, _ in
            isHanging.fire()
            await wakeUp.wait()
        })
        await isHanging.wait()
        takeover.releaseAll(seat: FakeValidity.otherSeat)
        #expect(record.all == untilTheDrag)
        takeover.releaseAll(seat: FakeValidity.seat)
        takeover.releaseAll(seat: FakeValidity.seat)
        #expect(record.all == untilTheDrag + undone, "it returns only after everything was let go")
        wakeUp.fire()
        #expect(await result == .failure(.stopped))
        #expect(record.all == untilTheDrag + undone)
    }

    @Test func anEventThatHangsHoldsUpNoRelease() async {
        let (hands, holds) = (FakeHands(record), FakeHolds(record))
        hands.hangs.store(true, ordering: .releasing)
        let takeover = takeover(holds: holds, hands: hands, releaseLimit: .milliseconds(1))
        async let result = run(takeover, drag())
        await hands.isHanging.wait()
        takeover.releaseAll(seat: FakeValidity.seat)
        #expect(record.all == untilTheDrag)
        #expect(holds.hurries == [.milliseconds(250)], "the watchdog lets go, because this app cannot")
        #expect(!focus.isRunning)
        hands.goesOn.signal()
        #expect(await result == .failure(.stopped))
        await hands.returned.wait()
        #expect(record.all.filter { $0.hasPrefix("up") } == ["up button 0"], "and the app, once it can")
        #expect(!record.all.contains("late"))
    }

    /// An event hangs, so only the watchdog can let go in time. The stop shortcut is a key itself, so its input
    /// comes first.
    @Test(arguments: [
        ["input"], ["space"], ["loss"], ["release"], ["stop"], ["input", "stop"], ["space", "stop"], ["release", "stop"],
    ])
    func everyEndingHurriesTheWatchdog(_ steps: [String]) async {
        let (hands, holds) = (FakeHands(record), FakeHolds(record))
        hands.hangs.store(true, ordering: .releasing)
        let takeover = takeover(holds: holds, hands: hands, releaseLimit: .milliseconds(1))
        async let result = run(takeover, drag())
        await hands.isHanging.wait()
        for (place, step) in steps.enumerated() {
            let before = holds.hurries.count
            switch step {
            case "input": monitor.send(.input)
            case "space": target.changeSpace()
            case "loss": holds.lose(isTold: true)
            case "release": takeover.releaseAll(seat: FakeValidity.seat)
            default: validity.stop()
            }
            if place == 0 || step == "stop" { #expect(holds.hurries.count > before, "\(steps), step \(place)") }
        }
        #expect(holds.hurries.allSatisfy { $0 == .milliseconds(250) })
        hands.goesOn.signal()
        _ = await result
        #expect(record.all.filter { $0 == "up button 0" }.count == 1)
    }

    @Test func aStopDuringTheReleaseHurriesTheWatchdogAgain() async {
        let (hands, holds, goOn) = (FakeHands(record), FakeHolds(record), Signal())
        hands.releaseHangs.store(true, ordering: .releasing)
        let takeover = takeover(holds: holds, hands: hands, releaseLimit: .milliseconds(1))
        // The action goes on until the stop has come. Otherwise it can be over, and then nobody needs to hear of it.
        async let result = run(takeover, drag { [monitor] _, _ in
            monitor.send(.input)
            await goOn.wait()
        })
        await hands.isHanging.wait()
        let before = holds.hurries.count
        validity.stop()
        #expect(holds.hurries.count > before)
        goOn.fire()
        hands.goesOn.signal()
        _ = await result
    }

    /// After a swipe to another Space nothing can undo a drag safely, so none begins.
    @Test func whatIsHeldIsNotMovedToAnotherPlace() async {
        for event in [{ .drag(at: CGPoint(x: 40, y: 0)) }, { .move(at: CGPoint(x: 40, y: 0)) }] as [@Sendable () -> CGEvent] {
            let record = Record()
            let hands = FakeHands(record)
            let result = await run(takeover(holds: FakeHolds(record), hands: hands), { gesture, permit throws(ActionError) in
                try await gesture.press(.left, permit, texts: .compared, .leftDown)
                try gesture.post(permit, texts: .compared, event())
            })
            #expect(record.all == ["will hold button 0", "down button 0"] + undone)
            guard case .failure(.dispatchedUnverified) = result else { return #expect(Bool(false), "\(result)") }
        }
        let withAModifier = await run(takeover(), { gesture, permit throws(ActionError) in
            try await gesture.press(.shift, permit, texts: .compared, .key(56, isDown: true))
            try gesture.post(permit, texts: .compared, .move(at: CGPoint(x: 40, y: 0)))
        })
        #expect(withAModifier == .success(.restored), "a held key drags nothing")
    }

    /// The hand of the person can have moved the pointer with our button down.
    @Test func aButtonIsLetGoWhereItWasPressed() async {
        let hands = FakeHands(record)
        _ = await run(takeover(hands: hands), { [monitor] gesture, permit throws(ActionError) in
            try await gesture.press(.left, permit, texts: .compared, .mouse(.leftMouseDown, at: CGPoint(x: 7, y: 8)))
            hands.personMoves(to: CGPoint(x: 300, y: 300))
            monitor.send(.input)
            await hands.returned.wait()
        })
        #expect(hands.releasedAt == [CGPoint(x: 7, y: 8)])
        #expect(hands.cursor == FakeHands.start)
    }

    @Test func aMovementWithSomethingHeldNeedsTheApprovedWindow() async {
        let result = await run(takeover(), { [target] gesture, permit throws(ActionError) in
            try await gesture.press(.shift, permit, texts: .compared, .key(56, isDown: true))
            target.cover()
            try gesture.post(permit, texts: .compared, .move)
        })
        #expect(record.all == ["will hold key 56", "down key 56", "up key 56", "cursor 100,200", "released 1"])
        guard case .failure(.dispatchedUnverified) = result else { return #expect(Bool(false), "\(result)") }
    }

    /// Every takeover follows an approval, so its driver has to compare the texts. One that did not gets no event.
    @Test(arguments: [true, false]) func aTakeoverPostsNothingForADriverThatDidNotCompareTheTexts(isPress: Bool) async {
        let takeover = takeover()
        await #expect(throws: ActionError.notDispatched(.textsNotCompared)) {
            _ = try await takeover.run(validity.permit(.takeOverPointer, textsMustBeUnchanged: true)) { gesture, permit throws(ActionError) in
                if isPress {
                    try await gesture.press(.left, permit, texts: .notCompared, .leftDown)
                } else {
                    try gesture.post(permit, texts: .notCompared, .move)
                }
            }
        }
        #expect(record.all == (isPress ? ["will hold button 0", "released 1"] : []))
        #expect(validity.events == 0 && !focus.isRunning)
    }

    @Test func thePointerStaysWhileThePersonHoldsAnyButton() async {
        let hands = FakeHands(record)
        let result = await run(takeover(hands: hands), { [person] gesture, permit throws(ActionError) in
            try await gesture.press(.left, permit, texts: .compared, .mouse(.leftMouseDown, at: CGPoint(x: 7, y: 8)))
            hands.personMoves(to: CGPoint(x: 300, y: 300))
            person.now { $0.held = [.button(1)] }
            gesture.letGo(.left)
        })
        #expect(record.all == ["will hold button 0", "down button 0", "up button 0", "released 1"], "ours is let go")
        #expect(hands.cursor == CGPoint(x: 300, y: 300))
        #expect(result == .success(.violated([.systemCursor])))
    }

    @Test func aButtonIsNotHeldForLong() async {
        let (hands, pressed, goOn) = (FakeHands(record), Signal(), Signal())
        async let result = run(takeover(hands: hands), { gesture, permit throws(ActionError) in
            try await gesture.press(.left, permit, texts: .compared, .leftDown)
            pressed.fire()
            await goOn.wait()
        })
        await pressed.wait()
        clock.advance(by: .milliseconds(199))
        #expect(record.all == ["will hold button 0", "down button 0"])
        clock.advance(by: .milliseconds(1))
        await hands.returned.wait()
        #expect(record.all.starts(with: ["will hold button 0", "down button 0", "up button 0", "cursor 100,200"]))
        goOn.fire()
        guard case .failure(.dispatchedUnverified) = await result else { return #expect(Bool(false), "a long press is no click") }
    }

    @Test func aModifierIsHeldAsLongAsTheAction() async {
        let holds = FakeHolds(record)
        let result = await run(takeover(holds: holds), { [clock] gesture, permit throws(ActionError) in
            try await gesture.press(.shift, permit, texts: .compared, .key(56, isDown: true))
            clock.advance(by: .seconds(1))
            try gesture.post(permit, texts: .compared, .move)
        })
        #expect(result == .success(.restored))
        #expect(holds.limits == [.seconds(11)])
    }

    @Test func onlyMovementsAndPressesAreOnTheList() async {
        for event in [{ .scroll }, { .typed(23) }, { .typed(24) }, { .typed(29) }, { .typed(40) }] as [@Sendable () -> CGEvent] {
            let result = await run(takeover(), { gesture, permit throws(ActionError) in try gesture.post(permit, texts: .compared, event()) })
            #expect(result == .failure(.notDispatched(.unsupported)))
        }
        #expect(record.all == [])
    }

    /// One point further with every button would drag as well.
    @Test func everyPressStaysAtTheFirstPlace() async {
        _ = await run(takeover(), { gesture, permit throws(ActionError) in
            try await gesture.press(.left, permit, texts: .compared, .leftDown)
            try await gesture.press(.button(1), permit, texts: .compared, .mouse(.rightMouseDown, at: CGPoint(x: 1, y: 0)))
            let third = CGEvent.mouse(.otherMouseDown, at: CGPoint(x: 2, y: 0))
            third.setIntegerValueField(.mouseEventButtonNumber, value: 2)
            try await gesture.press(.button(2), permit, texts: .compared, third)
        })
        #expect(record.all.filter { $0.hasPrefix("down") } == ["down button 0", "down button 1"])
    }

    @Test func thereIsOneGestureAtATime() async {
        let takeover = takeover(focus: FakeFocus(refusesASecond: false))
        let inner = Record()
        let outer = await run(takeover, { [validity] _, _ throws(ActionError) in
            do throws(ActionError) {
                _ = try await takeover.run(validity.permit(.takeOverPointer)) { _, _ in }
                inner.add("ran")
            } catch {
                inner.add(error == .notDispatched(.unsupported) ? "refused" : "\(error)")
            }
        })
        #expect(outer == .success(.restored))
        #expect(inner.all == ["refused"])
    }

    /// Whatever the order, nothing is pressed after the end and every press is let go of.
    @Test func inputOfThePersonAtAnyMomentLeavesNothingPressed() async {
        for _ in 0..<1000 {
            let record = Record()
            let takeover = PointerTakeover(
                hands: FakeHands(record), person: person, monitor: monitor, holds: FakeHolds(record), focus: focus, target: target, clock: clock,
                releaseLimit: .seconds(5), isReleaseAfterDeathShown: true
            )
            async let result = run(takeover, { [monitor] gesture, permit throws(ActionError) in
                Task.detached { monitor.send(.input) }
                try await gesture.press(.left, permit, texts: .compared, .leftDown)
                try gesture.post(permit, texts: .compared, .move)
            })
            _ = await result
            let all = record.all
            #expect(all.filter { $0 == "down button 0" }.count == all.filter { $0 == "up button 0" }.count)
            if let up = all.firstIndex(of: "up button 0") { #expect(!all[up...].contains("down button 0") && !all[up...].contains("move")) }
        }
    }
}

@Suite struct ScreenWindowTests {
    private let target = WindowRef(pid: 200, windowID: 10)

    private func window(_ pid: Int32, _ id: UInt32, layer: Int = 0, x: Double = 0, isVisible: Bool = true) -> ScreenWindow {
        ScreenWindow(
            window: WindowRef(pid: pid, windowID: id), layer: layer, frame: CGRect(x: x, y: 0, width: 100, height: 100), isVisible: isVisible
        )
    }

    private func isOnTop(_ windows: ScreenWindow...) -> Bool {
        ScreenWindow.isOnTop(target, at: CGPoint(x: 50, y: 50), in: windows, ownPid: 1)
    }

    @Test func onlyTheApprovedWindowAndTheMenusOfItsAppCount() {
        let approved = window(200, 10)
        #expect(isOnTop(approved, window(300, 30)))
        #expect(isOnTop(window(200, 11, layer: 101), approved), "a menu")
        #expect(isOnTop(window(1, 5, layer: 25), window(300, 30, isVisible: false), window(300, 31, x: 500), approved))
        #expect(!isOnTop(window(200, 11), approved), "another window of the app")
        #expect(!isOnTop(window(300, 30), approved))
        #expect(!isOnTop(window(400, 40, layer: 20), approved), "the Dock during Mission Control")
        #expect(!isOnTop())
    }
}

@Suite struct PersonPrivacyTests {
    /// The text of a key of the person goes into the monitor, and nothing of it comes out.
    @Test func nothingThatThePersonTypesIsKept() throws {
        let marker = "비밀-marker-7731"
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 7, keyDown: true))
        let characters = Array(marker.utf16)
        key.keyboardSetUnicodeString(stringLength: characters.count, unicodeString: characters)
        let signal = try #require(TapPersonMonitor.signal(.keyDown, key, tag: 42))
        var seen = ""
        dump(signal, to: &seen)
        #expect(!seen.contains(marker) && !seen.contains("7"))

        let gesture = PointerGesture(
            seat: FakeValidity.seat, window: WindowRef(pid: 200, windowID: 10), start: .zero, hands: FakeHands(Record()),
            person: FakePerson(), holds: FakeHolds(Record()), target: FakeTarget(), clock: FakeClock(), releaseLimit: .seconds(5)
        )
        gesture.cut(signal == .input ? .person : .unseen)
        dump(gesture.end(.finished), to: &seen)
        dump(gesture, to: &seen)
        #expect(!seen.contains(marker))
    }

    @Test func theTapAsksForGesturesOfTheTrackpad() {
        for type in [18, 19, 20, 29, 30, 31, 32] { #expect(TapPersonMonitor.mask & 1 << type != 0) }
    }

    @Test func onlyTheTagOfThisAppIsNotThePerson() throws {
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 7, keyDown: true))
        #expect(TapPersonMonitor.signal(.keyDown, key, tag: 42) == .input)
        key.setIntegerValueField(.eventSourceUserData, value: 42)
        #expect(TapPersonMonitor.signal(.keyDown, key, tag: 42) == nil)
        #expect(TapPersonMonitor.signal(.keyDown, key, tag: 43) == .input)
        #expect(TapPersonMonitor.signal(.tapDisabledByTimeout, key, tag: 42) == .lost)
    }
}
