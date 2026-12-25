import Synchronization
import Testing
@_spi(PermitMint) @testable import SeatCore

private final class ScriptedValidity: PermitValidity {
    let stopSignal = StopSignal()
    private let epoch = Mutex<UInt64>(0)
    private let checks = Mutex(0)
    private let failure: ActionError?

    init(failure: ActionError? = nil) { self.failure = failure }

    var currentEpoch: UInt64 { epoch.withLock { $0 } }

    func authorizeEvent(deadline: Moment, unless refusal: ActionError?) throws(ActionError) {
        checks.withLock { $0 += 1 }
        if let failure { throw failure }
        if let refusal { throw refusal }
    }

    func advanceEpoch() { epoch.withLock { $0 += 1 } }

    var eventChecks: Int { checks.withLock { $0 } }
}

private func permit(_ validity: ScriptedValidity, textsMustBeUnchanged: Bool = false) -> ActionPermit {
    ActionPermit(
        seat: SeatID(slot: 0, serial: 1), window: WindowRef(pid: 1, windowID: 1), guardPlan: .verifyOnly,
        epoch: validity.currentEpoch, deadline: Moment(sinceOrigin: .seconds(5)), textsMustBeUnchanged: textsMustBeUnchanged, validity: validity
    )
}

@Test func permitComparesTheStopEpochFirst() {
    let validity = ScriptedValidity(failure: .deadline)
    let stale = permit(validity)
    validity.advanceEpoch()
    #expect(throws: ActionError.stopped) { try stale.authorize(texts: .compared) }
    #expect(validity.eventChecks == 0)
}

@Test func permitRefusesTextsThatWereNotComparedOnlyWhenTheyMustBeUnchanged() throws {
    let strict = permit(ScriptedValidity(), textsMustBeUnchanged: true)
    #expect(throws: ActionError.notDispatched(.textsNotCompared)) { try strict.authorize(texts: .notCompared) }
    try strict.authorize(texts: .compared)
    try permit(ScriptedValidity()).authorize(texts: .notCompared)
    let ended = permit(ScriptedValidity(failure: .deadline), textsMustBeUnchanged: true)
    #expect(throws: ActionError.deadline) { try ended.authorize(texts: .notCompared) }
}

@Test func aStopCheckOutlivesItsPermitAndAuthorizesNothing() {
    let validity = ScriptedValidity(), check = permit(validity).stopCheck
    #expect(!check.isStopped)
    validity.advanceEpoch()
    #expect(check.isStopped)
    #expect(validity.eventChecks == 0)
}

@Test func aStopIsAnnouncedOnceAndOnlyToWhoeverStillWatches() {
    let validity = ScriptedValidity(), check = permit(validity).stopCheck, told = Mutex<[String]>([])
    func watch(_ name: String) -> StopWatch { check.whenStopped { told.withLock { $0.append(name) } } }
    let kept = watch("kept"), ended = watch("ended")
    _ = watch("let go")
    ended.end()
    validity.stopSignal.raise()
    #expect(check.isStopped)
    #expect(told.withLock { $0 } == ["kept"])
    validity.stopSignal.raise()
    let late = watch("late")
    #expect(told.withLock { $0 } == ["kept", "late"])
    withExtendedLifetime((kept, late)) {}
}

/// What a watch keeps is let go with it, and that can be the last reference to another watch of the same permit.
@Test func aWatchThatHoldsAnotherOneCanEnd() async {
    await #expect(processExitsWith: .success) {
        final class Holder: Sendable {
            let watch: StopWatch
            init(_ watch: StopWatch) { self.watch = watch }
        }
        let signal = StopSignal()
        var holder: Holder? = Holder(StopWatch(signal) {})
        let outer = StopWatch(signal) { [holder] in _ = holder }
        holder = nil
        outer.end()
    }
}

/// The epoch moves before the signal is raised, and somebody can begin to watch in between.
@Test func aStopThatWasNotAnnouncedYetIsToldAtOnceAndNotAgain() {
    let validity = ScriptedValidity(), check = permit(validity).stopCheck, told = Mutex(0)
    validity.advanceEpoch()
    let watch = check.whenStopped { told.withLock { $0 += 1 } }
    #expect(told.withLock { $0 } == 1)
    validity.stopSignal.raise()
    #expect(told.withLock { $0 } == 1)
    withExtendedLifetime(watch) {}
}

@Test func permitForwardsTheEnginesVerdict() throws {
    try permit(ScriptedValidity()).authorize(texts: .compared)
    #expect(throws: ActionError.deadline) { try permit(ScriptedValidity(failure: .deadline)).authorize(texts: .compared) }
}

@Test func intentNeverRevealsTypedText() {
    let intent = Intent.typeText("hunter2 marker", into: .element(ElementRef(token: "field")))
    var dumped = ""
    dump(intent, to: &dumped)
    #expect(!dumped.contains("hunter2"))
    #expect(!String(describing: intent).contains("hunter2"))
    #expect(!String(reflecting: intent).contains("hunter2"))
    #expect(dumped.contains("typeText"))
}

@Test func proximityComparesWithTheHumansKeyWindow() {
    let key = WindowRef(pid: 7, windowID: 1)
    #expect(Proximity(target: key, humanFocus: .window(key)) == .sameWindow)
    #expect(Proximity(target: WindowRef(pid: 7, windowID: 2), humanFocus: .window(key)) == .sameApp)
    #expect(Proximity(target: WindowRef(pid: 8, windowID: 1), humanFocus: .window(key)) == .otherApp)
    #expect(Proximity(target: key, humanFocus: .noKeyWindow(frontApp: nil)) == .otherApp)
    #expect(Proximity(target: key, humanFocus: .noKeyWindow(frontApp: 7)) == .sameApp)
}

@Test func proximityIsUnknownWhenTheTargetMayBeTheKeyWindow() {
    let target = WindowRef(pid: 7, windowID: 1)
    #expect(Proximity(target: target, humanFocus: .unknown(frontApp: nil)) == nil)
    #expect(Proximity(target: target, humanFocus: .unknown(frontApp: 7)) == nil)
    #expect(Proximity(target: target, humanFocus: .unknown(frontApp: 8)) == .otherApp)
}

@Test func focusLogKeepsEveryVisitSinceAMark() {
    let a = HumanFocus.window(WindowRef(pid: 1, windowID: 1)), b = HumanFocus.window(WindowRef(pid: 1, windowID: 2))
    var log = HumanFocusLog(a)
    let mark = log.trail(since: nil).mark
    log.record(a)
    #expect(log.trail(since: mark).focuses == [a])
    log.record(b)
    log.record(a)
    #expect(log.trail(since: mark).focuses == [a, b, a])
    #expect(log.trail(since: nil).focuses == [a])
    #expect(log.trail(since: log.trail(since: nil).mark).focuses == [a])
}

@Test func droppedFocusHistoryReadsAsUnknown() {
    func window(_ id: Int) -> HumanFocus { .window(WindowRef(pid: 1, windowID: UInt32(id))) }
    var log = HumanFocusLog(window(0))
    let mark = log.trail(since: nil).mark
    for id in 1..<HumanFocusLog.capacity { log.record(window(id)) }
    #expect(log.trail(since: mark).focuses == (0..<HumanFocusLog.capacity).map(window))
    log.record(window(HumanFocusLog.capacity))
    #expect(log.trail(since: mark).focuses.first == .unknown(frontApp: nil))
    #expect(log.trail(since: mark).current == window(HumanFocusLog.capacity))
}
