import CoreGraphics
import Foundation
@_spi(PermitMint) import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import Testing
@_spi(EventCase) @testable import EventDriver
@testable import GuardKit
@testable import SystemKit

private let leased = WindowRef(pid: 200, windowID: 10)
private let persons = WindowRef(pid: 300, windowID: 1)
private let pointer = WindowRef(pid: 1, windowID: 90), screen = WindowRef(pid: 1, windowID: 91), menu = WindowRef(pid: 300, windowID: 92)
private let start = ProcessStart(seconds: 7, microseconds: 8)
private let element = Target.element(ElementRef(token: "e1"))
private let click = Intent.click(element)

private final class Record: Sendable {
    private let entries = Mutex<[String]>([])
    var all: [String] { entries.withLock { $0 } }
    func add(_ entry: String) { entries.withLock { $0.append(entry) } }
}

private struct StillClock: EngineClock {
    var now: Moment { Moment(sinceOrigin: .zero) }
    func sleep(until deadline: Moment) async throws {}
}

private struct IdlePerson: PersonInput {
    var isPressing: Bool? { false }
    var isPressingKey: Bool? { false }
    var isSecureInputOn: Bool { false }
    func holds(_ input: HeldInput) -> Bool { false }
    func isComposing() async -> Bool? { false }
}

private struct Hands: ProcessHands {
    let record: Record
    var whilePosting: @Sendable () -> Void = {}
    func processStart(_ pid: Int32) -> ProcessStart? { start }
    func post(_ event: CGEvent, to pid: Int32) {
        let name = switch event.type {
        case .leftMouseDown: "down"
        case .leftMouseUp: "up"
        case .scrollWheel: "scroll \(Int(event.getDoubleValueField(.scrollWheelEventDeltaAxis1)))"
        default: "other"
        }
        record.add("\(name) in \(pid)")
        whilePosting()
    }
}

private struct Holds: HoldReporting {
    struct Watch: HoldWatch { func stop() {} }
    let isAvailable: Bool
    let told: Record
    func willHold(_ input: HeldInput, in sink: InputSink, for limit: Duration) async -> HoldID? {
        told.add("hold")
        return isAvailable ? HoldID(number: 1) : nil
    }
    func didRelease(_ hold: HoldID) { told.add("forget") }
    func letGoSoon(_ hold: HoldID, within limit: Duration) { told.add("let go soon") }
    func whenLost(_ lost: @escaping @Sendable () -> Void) -> any HoldWatch { Watch() }
}

/// Keeps the history of the front app as the real source does.
private final class Desk: EventDesk {
    struct State: Sendable {
        fileprivate var log = HumanFocusLog(.window(persons))
        /// Above both there are the pointer, a menu and a window of macOS over the whole screen, as on every Mac.
        var order = [pointer, screen, menu, persons, leased]
        var isOnScreen = true
        var isListed = true
        var isReadable = true
        var app: String? = "com.example.editor"
        var hasQuit = false
        var person = PersonTrace()

        mutating func bringForward(_ pid: Int32?) { log.record(pid == persons.pid ? .window(persons) : .noKeyWindow(frontApp: pid)) }

        /// The person presses a button, and their pointer is there now. Unless it has moved, it was there then too.
        mutating func pressed(in window: WindowRef, thenMoved: Bool = false) {
            let place = window == persons ? CGPoint(x: 250, y: 50) : window == menu ? CGPoint(x: 80, y: 50) : CGPoint(x: 20, y: 50)
            person = PersonTrace(
                pointer: place, sinceMove: thenMoved ? 0.1 : 5, sinceModifier: 5, sincePress: 0.2, within: .milliseconds(800))
        }
    }

    private let state = Mutex(State())
    func change(_ body: (inout State) -> Void) { state.withLock { body(&$0) } }
    func person(within limit: Duration) -> PersonTrace { state.withLock { $0.person } }
    func isRunning(_ pid: Int32) -> Bool { state.withLock { !$0.hasQuit } }

    func scene(since mark: HumanFocusMark?) -> EventScene? {
        state.withLock { state in
            guard state.isReadable else { return nil }
            func info(_ window: WindowRef, _ x: Double, _ width: Double, layer: Int) -> WindowInfo {
                WindowInfo(window: window, frame: CGRect(x: x, y: 0, width: width, height: 100), layer: layer, processStart: start)
            }
            var windows = [
                WindowInfo(window: persons, frame: CGRect(x: 200, y: 0, width: 100, height: 100), bundleIdentifier: "com.example.mail", processStart: start),
                info(pointer, 0, 300, layer: Int(CGWindowLevelForKey(.cursorWindow))), info(screen, 0, 300, layer: 24), info(menu, 60, 60, layer: 101),
            ]
            if state.isListed {
                windows.append(WindowInfo(
                    window: leased, frame: CGRect(x: 0, y: 0, width: 100, height: 100), isOnScreen: state.isOnScreen, appName: "Editor",
                    bundleIdentifier: state.app, processStart: start))
            }
            return EventScene(focus: state.log.trail(since: mark), windows: windows, order: state.order)
        }
    }
}

private struct Change: Sendable {
    let body: @Sendable (inout Desk.State) -> Void
    init(_ body: @escaping @Sendable (inout Desk.State) -> Void) { self.body = body }
}

/// The one look that every target gives.
private final class Targets: EventTargets {
    struct State: Sendable {
        var identity = "canvas"
        var firstError: ActionError?
        var lastError: ActionError?
        var proof = Proof.verified(Observation("changed"))
        var comparesTexts = true
        /// How long ago the texts were read when the engine is asked.
        var age = Duration.zero
        var duringLast: @Sendable () async -> Void = {}
        var duringEffect: @Sendable () async -> Void = {}
    }

    struct Look: EventLook {
        let state: State
        let texts: TextsLook
        var identity: String { state.identity }
        var textsReadAt: Moment { Moment(sinceOrigin: .zero - state.age) }
        var point: CGPoint { CGPoint(x: 5, y: 6) }
        func again(until deadline: Moment) async throws(ActionError) -> any EventLook {
            await state.duringLast()
            if let error = state.lastError { throw error }
            return self
        }
        func effect(until deadline: Moment) async -> Proof {
            await state.duringEffect()
            return state.proof
        }
    }

    private let state = Mutex(State())
    func change(_ body: (inout State) -> Void) { state.withLock { body(&$0) } }

    func look(at target: Target, in window: WindowRef, toClick: Bool, expect: Condition?, mustBeUnchanged: Bool, until deadline: Moment) async throws(ActionError) -> any EventLook {
        let state = state.withLock { $0 }
        if let error = state.firstError { throw error }
        return Look(state: state, texts: mustBeUnchanged && state.comparesTexts ? .compared : .notCompared)
    }
}

private final class Validity: PermitValidity {
    private let state = Mutex<(epoch: UInt64, events: Int)>((1, 0))
    let stopSignal = StopSignal()
    var currentEpoch: UInt64 { state.withLock { $0.epoch } }
    var events: Int { state.withLock { $0.events } }
    func stop() {
        state.withLock { $0.epoch += 1 }
        stopSignal.raise()
    }
    func authorizeEvent(deadline: Moment, unless refusal: ActionError?) throws(ActionError) {
        if let refusal { throw refusal }
        state.withLock { $0.events += 1 }
    }
}

private struct Harness {
    let record = Record(), told = Record(), desk = Desk(), targets = Targets(), validity = Validity()
    let driver: EventDriver
    static let seat = SeatID(slot: 0, serial: 1)

    init(clicks: Bool = true, scrolls: Bool = true, hasWatchdog: Bool = true, stopsWhilePosting: Bool = false, trail: EventTrail? = nil) {
        let clock = StillClock()
        let hands = Hands(record: record) { [validity] in if stopsWhilePosting { validity.stop() } }
        driver = EventDriver(
            permission: EventPermission(clicks: clicks, scrolls: scrolls), targets: targets, desk: desk,
            verify: VerifyOnlyGuard(person: IdlePerson(), hands: hands, holds: Holds(isAvailable: hasWatchdog, told: told), clock: clock),
            clock: clock, trail: trail
        )
    }

    func perform(_ intent: Intent = click, isApproved: Bool = false) async -> Result<Delivery, ActionError> {
        let permit = ActionPermit(
            seat: Self.seat, window: leased, guardPlan: .verifyOnly, epoch: 1, deadline: Moment(sinceOrigin: .seconds(10)),
            textsMustBeUnchanged: isApproved, validity: validity
        )
        do throws(ActionError) { return .success(try await driver.perform(intent, permit: permit)) } catch { return .failure(error) }
    }

    func offer(_ intent: Intent, _ proximity: Proximity = .otherApp) -> Offer? {
        driver.offer(intent, context: OfferContext(seat: Self.seat, window: leased, proximity: proximity))
    }
}

private extension Result where Success == Delivery, Failure == ActionError {
    var error: ActionError? { if case .failure(let error) = self { error } else { nil } }
    var report: HumanGuard.Report? { try? get().guardReport }
    var isVerified: Bool? { (try? get()).map { if case .verified = $0.proof { true } else { false } } }
}

@Suite(.timeLimit(.minutes(1))) struct EventDriverTests {
    @Test func aClickIsOnePressAndOneReleaseInTheLeasedApp() async {
        let h = Harness()
        let result = await h.perform()
        #expect(result.isVerified == true && result.report == .clean)
        #expect(h.record.all == ["down in 200", "up in 200"])
        #expect(h.validity.events == 1)
    }

    @Test func onlySingleClicksAndScrollsDownIntoOtherAppsAreOffered() {
        let h = Harness()
        #expect(h.offer(click) == Offer())
        #expect(h.offer(.click(.point(WindowPoint(x: 1, y: 1)))) == Offer())
        #expect(h.offer(.scroll(element, dx: 0, dy: 30)) == Offer())
        for proximity in [Proximity.sameApp, .sameWindow] { #expect(h.offer(click, proximity) == nil) }
        let others: [Intent] = [
            .hover(element), .typeText("a", into: element), .pressKey(KeyPress(key: "a")), .drag(from: element, to: element, kind: .pointer),
            .drag(from: element, to: element, kind: .html5), .scroll(element, dx: 0, dy: -30), .scroll(element, dx: 30, dy: 0),
            .scroll(element, dx: 0, dy: 9), .scroll(element, dx: 0, dy: .infinity),
        ]
        for intent in others { #expect(h.offer(intent) == nil, "\(intent)") }
    }

    @Test func withoutTheWatchdogNoClickIsOffered() {
        let h = Harness(hasWatchdog: false)
        #expect(h.offer(click) == nil)
        #expect(h.offer(.scroll(element, dx: 0, dy: 30)) != nil)
    }

    @Test func aDriverThatIsOffDoesNothingWhoeverAsks() async {
        let h = Harness(clicks: false, scrolls: false)
        for intent in [click, .scroll(element, dx: 0, dy: 30)] {
            #expect(h.offer(intent) == nil)
            #expect(await h.perform(intent).error == .notDispatched(.unsupported))
        }
        #expect(h.record.all == [])
    }

    @Test func anApprovedActionGoesOutOnlyIfItsTextsWereCompared() async {
        for intent in [click, .scroll(element, dx: 0, dy: 30)] {
            let h = Harness()
            #expect(await h.perform(intent, isApproved: true).isVerified == true)
            let blind = Harness()
            blind.targets.change { $0.comparesTexts = false }
            #expect(await blind.perform(intent, isApproved: true).error == .notDispatched(.textsNotCompared))
            #expect(blind.record.all == [] && blind.validity.events == 0)
        }
    }

    @Test func theTrailEndsAtTheCheckThatRefused() async {
        func last(_ change: @escaping @Sendable (Harness) -> Void) async -> EventTrail.Check? {
            let trail = EventTrail(clock: StillClock()), h = Harness(trail: trail)
            change(h)
            _ = await h.perform()
            return trail.steps.last?.check
        }
        #expect(await last { _ in } == .posted)
        #expect(await last { h in h.targets.change { $0.duringLast = { [desk = h.desk] in desk.change { $0.isListed = false } } } } == .seeWindow)
        #expect(await last { h in h.targets.change { $0.age = EventTicket.life } } == .ticket)
    }

    @Test func aLookThatIsTooOldIsNotActedOn() async {
        for intent in [click, .scroll(element, dx: 0, dy: 30)] {
            let h = Harness()
            h.targets.change { $0.age = EventTicket.life }
            #expect(await h.perform(intent).error == .notDispatched(.lookTooOld))
            #expect(h.record.all == [] && h.validity.events == 0)
        }
    }

    @Test func aLongWayIsScrolledInSmallSteps() async {
        let h = Harness()
        #expect(await h.perform(.scroll(element, dx: 0, dy: 75)).isVerified == true)
        #expect(h.record.all == ["scroll -3 in 200", "scroll -3 in 200", "scroll -1 in 200"])
        #expect(h.validity.events == 3)
    }

    @Test(arguments: [ActionError.notDispatched(.otherControl), .notDispatched(.surroundingsChanged), .notDispatched(.commandGoesElsewhere)])
    func whatALookRefusesIsNotClicked(_ error: ActionError) async {
        for isLast in [false, true] {
            let h = Harness()
            h.targets.change { if isLast { $0.lastError = error } else { $0.firstError = error } }
            #expect(await h.perform().error == error)
            #expect(h.record.all == [] && h.validity.events == 0)
        }
    }

    @Test(arguments: [
        (Change { $0.isOnScreen = false }, .unsupported), (Change { $0.isListed = false }, .staleElement),
        // Nobody could say afterwards what changed.
        (Change { $0.isReadable = false }, .humanPresent), (Change { $0.bringForward(nil) }, .humanPresent),
    ] as [(Change, NotDispatchedReason)])
    fileprivate func whereNothingCanBeSeenNothingIsClicked(_ change: Change, _ reason: NotDispatchedReason) async {
        let h = Harness()
        h.desk.change(change.body)
        #expect(await h.perform().error == .notDispatched(reason))
        #expect(h.record.all == [])
    }

    fileprivate typealias Pausing = (change: Change, found: Set<Disturbance>, pause: EventPause.Change, cause: EventPause.Cause)

    @Test(arguments: [
        (Change { $0.bringForward(200) }, [.activation], .appCameForward, .click),
        // For a moment only.
        (Change { $0.bringForward(200); $0.bringForward(300) }, [.activation], .appCameForward, .click),
        (Change { $0.bringForward(nil); $0.bringForward(300) }, [.activation], .notKnown, .personOrClick),
        // A third app that a click of ours may have opened.
        (Change { $0.bringForward(400) }, [.activation], .otherAppCameForward, .click),
        (Change { $0.order = [leased, persons] }, [.windowOrder], .windowCameForward, .click),
        (Change { $0.bringForward(200); $0.order = [leased, persons] }, [.activation, .windowOrder], .appCameForward, .click),
        (Change { $0.isReadable = false }, [.activation, .windowOrder], .notKnown, .personOrClick),
        // They did something, but it does not show that they went there.
        (Change { $0.bringForward(200); $0.person.usedModifier = true }, [.activation], .appCameForward, .personOrClick),
        (Change { $0.order = [leased, persons]; $0.person.usedModifier = true }, [.windowOrder], .windowCameForward, .personOrClick),
        (Change { $0.bringForward(200); $0.pressed(in: persons) }, [.activation], .appCameForward, .personOrClick),
        // Another Space, by a swipe of theirs or because an app came forward there.
        (Change { $0.isOnScreen = false; $0.order = []; $0.bringForward(200) }, [.activation], .appCameForward, .personOrClick),
        (Change { $0.isOnScreen = false; $0.order = []; $0.bringForward(400) }, [.activation], .otherAppCameForward, .personOrClick),
        // They pressed in their own window and moved the pointer over the clicked one.
        (Change { $0.bringForward(200); $0.pressed(in: leased, thenMoved: true) }, [.activation], .appCameForward, .personOrClick),
        (Change { $0.order = [leased, persons]; $0.pressed(in: leased, thenMoved: true) }, [.windowOrder], .windowCameForward, .personOrClick),
        // In a menu of their own app that lies over the clicked one.
        (Change { $0.bringForward(200); $0.pressed(in: menu) }, [.activation], .appCameForward, .personOrClick),
    ] as [Pausing])
    fileprivate func anAppThatMayHaveDisturbedThePersonGetsNoMoreUntilTheyAllowIt(_ one: Pausing) async {
        let h = Harness()
        h.targets.change { $0.duringEffect = { [desk = h.desk] in desk.change(one.change.body) } }
        #expect(await h.perform().report == .violated(one.found))
        h.desk.change { $0 = Desk.State() }
        h.targets.change { $0.duringEffect = {} }
        for intent in [click, .scroll(element, dx: 0, dy: 30)] {
            #expect(await h.perform(intent).error == .notDispatched(.clicksDisturbedPerson))
        }
        #expect(h.record.all.count == 2)
        #expect(h.driver.memory.pauses == [EventPause(app: "com.example.editor", appName: "Editor", change: one.pause, cause: one.cause)])
        h.driver.memory.allowAgain("com.example.editor")
        #expect(h.driver.memory.pauses.isEmpty)
        #expect(await h.perform().isVerified == true)
    }

    /// The receipt names it all the same, because the driver goes by signs.
    @Test(arguments: [
        // She clicks in the window that the agent works in.
        Change { $0.bringForward(200); $0.order = [leased, persons]; $0.pressed(in: leased) },
        // She quits her app, and macOS brings the next one forward.
        Change { $0.hasQuit = true; $0.order = [leased]; $0.bringForward(nil); $0.bringForward(200) },
        // She goes to a third app.
        Change { $0.bringForward(400); $0.person.usedModifier = true }, Change { $0.bringForward(400); $0.pressed(in: persons) },
    ])
    fileprivate func whatThePersonDidThemselvesSetsOffNoPause(_ change: Change) async {
        let h = Harness()
        h.targets.change { $0.duringEffect = { [desk = h.desk] in desk.change(change.body) } }
        guard case .violated(let found) = await h.perform().report else {
            Issue.record("the receipt does not name it")
            return
        }
        #expect(found.contains(.activation))
        #expect(h.driver.memory.pauses.isEmpty)
        h.desk.change { $0 = Desk.State() }
        #expect(await h.perform().error == nil)
    }

    @Test func whereThePersonPressedIsKnownOnlyWhileThePointerHasNotMoved() {
        func trace(move: Double, press: Double, modifier: Double = 9) -> PersonTrace {
            PersonTrace(pointer: CGPoint(x: 1, y: 2), sinceMove: move, sinceModifier: modifier, sincePress: press, within: .milliseconds(500))
        }
        #expect(trace(move: 0.4, press: 0.3).pressedAt == CGPoint(x: 1, y: 2))
        #expect(trace(move: 0.2, press: 0.3).pressedAt == nil && trace(move: 0.2, press: 0.3).usedButton)
        #expect(trace(move: 9, press: 0.6).pressedAt == nil && !trace(move: 9, press: 0.6).mayHaveSwitched)
        #expect(trace(move: 9, press: 9, modifier: 0.5).mayHaveSwitched)
    }

    @Test func theFirstReasonOfAPauseStays() {
        let memory = EventMemory()
        for cause in EventPause.Cause.allCases { memory.pause(EventPause(app: "a", appName: nil, change: .appCameForward, cause: cause)) }
        memory.pause(EventPause(app: "b", appName: nil, change: .notKnown, cause: .personOrClick))
        #expect(memory.pauses.map(\.app) == ["a", "b"] && memory.pauses[0].cause == .click)
        #expect(memory.pausedApps == ["a", "b"])
    }

    @Test func aSwitchOfThePersonBeforeThePressIsNotOurs() async {
        let h = Harness()
        h.targets.change { $0.duringLast = { [desk = h.desk] in desk.change { $0.bringForward(400) } } }
        #expect(await h.perform().report == .clean)
        #expect(h.driver.memory.pausedApps.isEmpty && h.record.all.count == 2)
    }

    /// The person used the mouse, but a browser can as well have come up behind a link that was clicked for the agent.
    @Test func anotherAppThatThePersonMayHaveSwitchedToIsNamedAndSetsOffNoPause() async throws {
        let h = Harness()
        h.targets.change {
            $0.duringEffect = { [desk = h.desk] in
                desk.change {
                    $0.bringForward(400)
                    $0.person.usedButton = true
                }
            }
        }
        let delivery = try await h.perform().get()
        #expect(delivery.guardReport == .violated([.activation]))
        #expect(delivery.proof != .verified(Observation("changed")), "the receipt says more than what the click did")
        #expect(h.driver.memory.pausedApps.isEmpty)
        #expect(await h.perform().error == nil)
    }

    @Test func aPauseThatAnotherAgentSetOffDuringTheLookCounts() async {
        let h = Harness()
        h.targets.change { $0.duringLast = { [driver = h.driver] in driver.memory.pause(EventPause(app: "com.example.editor", appName: nil, change: .notKnown, cause: .personOrClick)) } }
        #expect(await h.perform().error == .notDispatched(.clicksDisturbedPerson))
        #expect(h.record.all == [])
    }

    /// The view may take no clicks while its app is in the background, and nothing says so.
    @Test func aClickWithoutAnEffectIsUncertainAndNotRepeatedOnTheSameView() async {
        let h = Harness()
        h.targets.change { $0.proof = .unverified(Observation("no change")) }
        #expect(await h.perform().isVerified == false)
        #expect(await h.perform().error == .notDispatched(.ignoresBackgroundClicks))
        #expect(h.record.all.count == 2)
        h.targets.change { ($0.identity, $0.proof) = ("other", .verified(Observation("changed"))) }
        #expect(await h.perform().isVerified == true)
        #expect(await h.perform().isVerified == true)
    }

    @Test func aStopBeforeTheEventMeansNothingIsPosted() async {
        let h = Harness()
        h.targets.change { $0.duringLast = { [validity = h.validity] in validity.stop() } }
        #expect(await h.perform().error == .stopped)
        #expect(h.record.all == [])
    }

    /// The watchdog would let go after a moment, and in an app that hangs the last look takes longer.
    @Test(arguments: [true, false]) func beforeThePressTheWatchdogOnlyForgets(isStop: Bool) async {
        let h = Harness(), atOnce = Record()
        h.targets.change {
            $0.duringLast = { [validity = h.validity, driver = h.driver, told = h.told] in
                if isStop { validity.stop() } else { await driver.releaseAll(seat: Harness.seat) }
                for entry in told.all { atOnce.add(entry) }
            }
        }
        #expect(await h.perform().error == .stopped)
        #expect(atOnce.all == ["hold", "forget"])
        #expect(!h.told.all.contains("let go soon") && h.record.all == [])
    }

    @Test func aClickThatIsBeingPostedIsLetGoOfSoon() async {
        let h = Harness(stopsWhilePosting: true)
        _ = await h.perform()
        #expect(h.told.all.contains("let go soon") && h.record.all == ["down in 200", "up in 200"])
    }

    @Test func aReleaseDropsWhatIsNotPostedYetAndWaitsForNothingAfterwards() async {
        let h = Harness()
        h.targets.change { $0.duringLast = { [driver = h.driver] in await driver.releaseAll(seat: Harness.seat) } }
        #expect(await h.perform().error == .stopped)
        #expect(h.record.all == [])
        h.targets.change {
            $0.duringLast = {}
            $0.duringEffect = { [driver = h.driver] in await driver.releaseAll(seat: Harness.seat) }
        }
        #expect(await h.perform().isVerified == true, "the button is up, so nobody waits for the effect")
    }
}

@Suite struct EventSceneTests {
    private let dialog = WindowRef(pid: 200, windowID: 11), behind = WindowRef(pid: 400, windowID: 4)

    private func disturbs(_ before: [WindowRef], _ after: [WindowRef]) -> Bool {
        let desk = Desk()
        desk.change { $0.order = before }
        guard let first = desk.scene(since: nil) else { return false }
        desk.change { $0.order = after }
        return first.disturbances(until: desk.scene(since: first.focus.mark), by: 200).contains(.windowOrder)
    }

    @Test func onlyAWindowThatPassesOneOfAnotherAppCounts() {
        #expect(!disturbs([persons, leased, behind], [persons, leased, behind]))
        #expect(!disturbs([persons, leased, behind], [persons, dialog, leased, behind]), "a dialog over its own window")
        #expect(!disturbs([persons, leased, behind], [persons, behind]), "it closed")
        #expect(!disturbs([persons, leased], [persons, leased, behind]), "another app opened a window behind")
        #expect(!disturbs([persons, dialog, leased, behind], [persons, leased, dialog, behind]), "its own order")
        #expect(disturbs([persons, leased, behind], [dialog, persons, leased, behind]), "a dialog over the window of the person")
        #expect(disturbs([persons, leased, behind], [leased, persons, behind]))
        #expect(disturbs([persons, leased, behind, dialog], [persons, leased, dialog, behind]))
    }
}

@Suite struct EventPermissionTests {
    private static let parts = ["click", "repeatClick", "clickPlaces", "scroll"]

    private func report(_ changed: [String: String] = [:], verdict: String = "go", build: String = "X") -> CapabilityReport {
        let parts = Self.parts.map { #""\#($0)": "\#(changed[$0] ?? "go")""# }.joined(separator: ",")
        let json = #"{"\#(build)": {"other-app-first-mouse-click": {"verdict": "\#(verdict)", "subVerdicts": {\#(parts)}}}}"#
        return CapabilityReport(json: Data(json.utf8), osBuild: "X")
    }

    private func isOn(_ report: CapabilityReport, isReleaseShown: Bool = true) -> [Bool] {
        let permission = EventPermission(report: report, isReleaseShown: isReleaseShown)
        return [permission.clicks, permission.scrolls]
    }

    @Test func everyConditionIsNeeded() {
        #expect(isOn(report()) == [true, true])
        for part in ["click", "repeatClick", "clickPlaces"] {
            for verdict in ["untested", "no-go"] { #expect(isOn(report([part: verdict])) == [false, false], "\(part) \(verdict)") }
        }
        #expect(isOn(report(["scroll": "untested"])) == [true, false])
        #expect(isOn(report(verdict: "untested")) == [false, false])
        #expect(isOn(report(build: "Y")) == [false, false], "another build of macOS")
        #expect(isOn(report(), isReleaseShown: false) == [false, false])
    }

    /// Whoever turns this on has the log of a screen run that shows it.
    @Test func theProductIsOffHoweverGoodTheReport() {
        #expect(!EventPermission(report: report()).clicks)
        #expect(!EventPermission(report: report()).scrolls)
    }
}
