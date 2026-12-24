import Synchronization
import Testing
@_spi(PermitMint) @testable import SeatCore

private final class ManualClock: EngineClock {
    private let offset = Mutex<Duration>(.zero)

    var now: Moment { Moment(sinceOrigin: offset.withLock { $0 }) }

    func sleep(until deadline: Moment) async throws {}

    func set(_ value: Duration) { offset.withLock { $0 = value } }
}

private func permit(stop: StopEpoch, revocation: PermitRevocation, clock: ManualClock) -> ActionPermit {
    ActionPermit(
        seat: SeatID(slot: 0, serial: 1), window: WindowRef(pid: 1, windowID: 1), guardPlan: .verifyOnly,
        deadline: Moment(sinceOrigin: .seconds(5)), stop: stop, epoch: stop.current,
        revocation: revocation, clock: clock
    )
}

@Test func permitAuthorizesUntilStopDeadlineOrRevocation() throws {
    let stop = StopEpoch()
    let revocation = PermitRevocation()
    let clock = ManualClock()
    let live = permit(stop: stop, revocation: revocation, clock: clock)
    try live.authorize()

    clock.set(.seconds(5))
    #expect(throws: ActionError.deadline) { try live.authorize() }

    clock.set(.zero)
    revocation.revoke()
    #expect(throws: ActionError.deadline) { try live.authorize() }
}

@Test func stopIsCheckedBeforeTheDeadline() {
    let stop = StopEpoch()
    let clock = ManualClock()
    let stale = permit(stop: stop, revocation: PermitRevocation(), clock: clock)
    clock.set(.seconds(10))
    stop.advance()
    #expect(throws: ActionError.stopped) { try stale.authorize() }
}

@Test func intentDescriptionsNeverContainTypedText() {
    let intent = Intent.typeText("hunter2 marker", into: nil)
    #expect(!String(describing: intent).contains("hunter2"))
    #expect(!String(reflecting: intent).contains("hunter2"))
    #expect(intent.kind == .typeText)
}

@Test func proximityComparesWithTheHumansKeyWindow() {
    let key = WindowRef(pid: 7, windowID: 1)
    #expect(Proximity(target: key, humanKeyWindow: key) == .sameWindow)
    #expect(Proximity(target: WindowRef(pid: 7, windowID: 2), humanKeyWindow: key) == .sameApp)
    #expect(Proximity(target: WindowRef(pid: 8, windowID: 1), humanKeyWindow: key) == .otherApp)
    #expect(Proximity(target: key, humanKeyWindow: nil) == .otherApp)
}

@Test func declaredRiskCannotLowerAnAssessment() {
    #expect(max(RiskLevel.risky, .safe) == .risky)
    #expect(max(RiskLevel.unclassified, .safe) == .unclassified)
}

@Test func dragKindSelectsTheIntentKind() {
    let from = Target.point(WindowPoint(x: 0, y: 0))
    let to = Target.element(ElementRef(token: "drop"))
    #expect(Intent.drag(from: from, to: to, kind: .html5).kind == .html5Drag)
    #expect(Intent.drag(from: from, to: to, kind: .pointer).kind == .pointerDrag)
    #expect(Intent.drag(from: from, to: to, kind: .pointer).target == to)
}
