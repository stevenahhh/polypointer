import Synchronization
import Testing
@_spi(PermitMint) @testable import SeatCore

private final class ScriptedValidity: PermitValidity {
    private let epoch = Mutex<UInt64>(0)
    private let checks = Mutex(0)
    private let failure: ActionError?

    init(failure: ActionError? = nil) { self.failure = failure }

    var currentEpoch: UInt64 { epoch.withLock { $0 } }

    func authorizeEvent(deadline: Moment) throws(ActionError) {
        checks.withLock { $0 += 1 }
        if let failure { throw failure }
    }

    func advanceEpoch() { epoch.withLock { $0 += 1 } }

    var eventChecks: Int { checks.withLock { $0 } }
}

private func permit(_ validity: ScriptedValidity) -> ActionPermit {
    ActionPermit(
        seat: SeatID(slot: 0, serial: 1), window: WindowRef(pid: 1, windowID: 1), guardPlan: .verifyOnly,
        epoch: validity.currentEpoch, deadline: Moment(sinceOrigin: .seconds(5)), validity: validity
    )
}

@Test func permitComparesTheStopEpochFirst() {
    let validity = ScriptedValidity(failure: .deadline)
    let stale = permit(validity)
    validity.advanceEpoch()
    #expect(throws: ActionError.stopped) { try stale.authorize() }
    #expect(validity.eventChecks == 0)
}

@Test func permitForwardsTheEnginesVerdict() throws {
    try permit(ScriptedValidity()).authorize()
    #expect(throws: ActionError.deadline) { try permit(ScriptedValidity(failure: .deadline)).authorize() }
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
    #expect(Proximity(target: key, humanKeyWindow: key) == .sameWindow)
    #expect(Proximity(target: WindowRef(pid: 7, windowID: 2), humanKeyWindow: key) == .sameApp)
    #expect(Proximity(target: WindowRef(pid: 8, windowID: 1), humanKeyWindow: key) == .otherApp)
    #expect(Proximity(target: key, humanKeyWindow: nil) == .otherApp)
}
