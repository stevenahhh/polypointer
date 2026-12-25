import CoreGraphics
import Dispatch
@_spi(PermitMint) import SeatCore
import Synchronization
import SystemKit
@testable import GuardKit

final class FakePerson: PersonInput {
    struct Doing {
        var isPressing: Bool? = false
        var isPressingKey: Bool? = false
        var isComposing: Bool? = false
        var isSecureInputOn = false
        var held: Set<HeldInput> = []
        /// Set when the answer about the composition comes only after this.
        var answersAfter: Signal?
    }

    private let doing: Mutex<Doing>

    init(_ doing: Doing = Doing()) { self.doing = Mutex(doing) }

    func now(_ change: (inout Doing) -> Void) { doing.withLock { change(&$0) } }

    var isPressing: Bool? { doing.withLock { now in now.isPressingKey.flatMap { key in now.isPressing.map { $0 || key } } } }
    var isPressingKey: Bool? { doing.withLock { $0.isPressingKey } }
    var isSecureInputOn: Bool { doing.withLock { $0.isSecureInputOn } }
    func holds(_ input: HeldInput) -> Bool { doing.withLock { $0.held.contains(input) } }
    func isComposing() async -> Bool? {
        await doing.withLock { $0.answersAfter }?.wait()
        return doing.withLock { $0.isComposing }
    }
}

final class FakeMonitor: PersonMonitor {
    private final class Watch: PersonWatch {
        let isOn = Atomic(true)
        var isSeeing: Bool { isOn.load(ordering: .acquiring) }
        func stop() { isOn.store(false, ordering: .releasing) }
    }

    private let canSee: Bool
    private let state = Mutex<(report: (@Sendable (PersonSignal) -> Void)?, watch: Watch?)>((nil, nil))

    init(canSee: Bool = true) { self.canSee = canSee }

    func watch(_ report: @escaping @Sendable (PersonSignal) -> Void) -> (any PersonWatch)? {
        guard canSee else { return nil }
        let watch = Watch()
        state.withLock { $0 = (report, watch) }
        return watch
    }

    func send(_ signal: PersonSignal) { state.withLock { $0.report }?(signal) }

    /// The tap is gone, and nobody says so.
    func goBlind() { state.withLock { $0.watch }?.stop() }

    var isWatching: Bool { state.withLock { $0.watch }?.isSeeing ?? false }
}

final class FakeHands: PointerHands {
    static let start = CGPoint(x: 100, y: 200)
    let record: Record
    let returned = Signal()
    /// While set, a drag hangs until `goesOn`.
    let hangs = Atomic(false)
    /// The same for a release.
    let releaseHangs = Atomic(false)
    let isHanging = Signal()
    let goesOn = DispatchSemaphore(value: 0)
    private let canReturn: Bool

    init(_ record: Record, canReturn: Bool = true) { (self.record, self.canReturn) = (record, canReturn) }

    private let state = Mutex<(cursor: CGPoint, releasedAt: [CGPoint])>((start, []))
    var cursor: CGPoint? { state.withLock { $0.cursor } }
    var releasedAt: [CGPoint] { state.withLock { $0.releasedAt } }
    func personMoves(to point: CGPoint) { state.withLock { $0.cursor = point } }

    func returnCursor(to point: CGPoint) -> Bool {
        if canReturn { state.withLock { $0.cursor = point } }
        guard point == Self.start else { return canReturn }
        record.add("cursor \(Int(point.x)),\(Int(point.y))")
        returned.fire()
        return canReturn
    }

    func letGo(_ input: HeldInput) {
        if releaseHangs.load(ordering: .acquiring) {
            isHanging.fire()
            _ = goesOn.wait(timeout: .now() + 10)
        }
        state.withLock { $0.releasedAt.append($0.cursor) }
        record.add("up \(input.name)")
    }
    func post(_ event: CGEvent) {
        record.add(event.name)
        if event.type != .keyDown, event.type != .flagsChanged { state.withLock { $0.cursor = event.location } }
        guard event.type == .leftMouseDragged, hangs.load(ordering: .acquiring) else { return }
        isHanging.fire()
        _ = goesOn.wait(timeout: .now() + 10)
    }
}

final class FakeTarget: PointerTarget {
    private struct Watch: PersonWatch {
        var isSeeing: Bool { true }
        func stop() {}
    }

    private let state = Mutex<(isOnTop: Bool, changed: (@Sendable () -> Void)?)>((true, nil))

    func watchSpace(_ changed: @escaping @Sendable () -> Void) -> any PersonWatch {
        state.withLock { $0.changed = changed }
        return Watch()
    }

    func isOnTop(_ window: WindowRef, at point: CGPoint) -> Bool { state.withLock { $0.isOnTop } }

    func cover() { state.withLock { $0.isOnTop = false } }
    func changeSpace() { state.withLock { $0.changed }?() }
}

final class FakeProcessHands: ProcessHands {
    private let record: Record
    private let start: ProcessStart?
    init(_ record: Record, start: ProcessStart?) { (self.record, self.start) = (record, start) }
    func processStart(_ pid: Int32) -> ProcessStart? { start }
    func post(_ event: CGEvent, to pid: Int32) { record.add("\(event.name) to \(pid)") }
}

/// Real events that nobody posts.
extension CGEvent {
    static var move: CGEvent { mouse(.mouseMoved) }
    static var drag: CGEvent { mouse(.leftMouseDragged) }
    static var late: CGEvent { mouse(.otherMouseDragged) }
    static var leftDown: CGEvent { mouse(.leftMouseDown) }
    static var leftUp: CGEvent { mouse(.leftMouseUp) }

    static func move(at point: CGPoint) -> CGEvent { mouse(.mouseMoved, at: point) }
    static func drag(at point: CGPoint) -> CGEvent { mouse(.leftMouseDragged, at: point) }

    static func mouse(_ type: CGEventType, from state: CGEventSourceStateID = .privateState, at point: CGPoint = .zero) -> CGEvent {
        CGEvent(mouseEventSource: CGEventSource(stateID: state), mouseType: type, mouseCursorPosition: point, mouseButton: .left)!
    }

    static var scroll: CGEvent {
        CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0)!
    }

    /// Also for types that Core Graphics does not name.
    static func typed(_ type: UInt32) -> CGEvent {
        let event = move
        event.type = CGEventType(rawValue: type)!
        return event
    }

    static func key(_ code: UInt16, isDown: Bool) -> CGEvent {
        CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: code, keyDown: isDown)!
    }

    var name: String {
        switch (type, kind) {
        case (.mouseMoved, _): "move"
        case (.leftMouseDragged, _): "drag"
        case (.otherMouseDragged, _): "late"
        case (.scrollWheel, _): "scroll"
        case (_, .press(let input)): "down \(input.name)"
        case (_, .release(let input)): "up \(input.name)"
        default: "event \(type.rawValue)"
        }
    }
}

final class FakeHolds: HoldReporting {
    let record: Record
    private let state: Mutex<(isAvailable: Bool, answers: Bool, last: UInt64, limits: [Duration])>
    /// Runs while the takeover waits for the answer.
    let whileWaiting = Mutex<(@Sendable () -> Void)?>(nil)

    init(_ record: Record, isAvailable: Bool = true, answers: Bool = true) {
        self.record = record
        state = Mutex((isAvailable, answers, 0, []))
    }

    var isAvailable: Bool { state.withLock { $0.isAvailable } }
    var limits: [Duration] { state.withLock { $0.limits } }

    func willHold(_ input: HeldInput, in sink: InputSink, for limit: Duration) async -> HoldID? {
        record.add("will hold \(input.name)")
        whileWaiting.withLock { $0 }?()
        return state.withLock { state in
            state.limits.append(limit)
            guard state.answers else { return nil }
            state.last += 1
            return HoldID(number: state.last)
        }
    }

    let released = Signal()
    func didRelease(_ hold: HoldID) {
        record.add("released \(hold.number)")
        released.fire()
    }

    private let hurried = Mutex<[Duration]>([])
    /// How soon the watchdog was told to let go by itself.
    var hurries: [Duration] { hurried.withLock { $0 } }
    func letGoSoon(_ hold: HoldID, within limit: Duration) { hurried.withLock { $0.append(limit) } }

    private struct Watch: HoldWatch { func stop() {} }
    private let lost = Mutex<(@Sendable () -> Void)?>(nil)

    func whenLost(_ lost: @escaping @Sendable () -> Void) -> any HoldWatch {
        self.lost.withLock { $0 = lost }
        return Watch()
    }

    /// The watchdog is gone. `isTold`: the gesture hears of it, instead of finding out itself.
    func lose(isTold: Bool) {
        state.withLock { $0.isAvailable = false }
        if isTold { lost.withLock { $0 }?() }
    }
}

final class FakeFocus: TakeoverFocus {
    private let stays: Bool
    private let refusesASecond: Bool
    private let state = Mutex((isRunning: false, begun: 0))

    init(stays: Bool = true, refusesASecond: Bool = true) { (self.stays, self.refusesASecond) = (stays, refusesASecond) }

    var isRunning: Bool { state.withLock { $0.isRunning } }

    func beginTakeover() -> Bool {
        state.withLock { state in
            guard !state.isRunning || !refusesASecond else { return false }
            state = (true, state.begun + 1)
            return true
        }
    }

    func endTakeover() -> Bool {
        state.withLock { $0.isRunning = false }
        return stays
    }
}

/// What the engine answers to each event.
final class FakeValidity: PermitValidity {
    private let state = Mutex<(epoch: UInt64, refusal: ActionError?, events: Int)>((1, nil, 0))
    /// Runs during every authorization, after which the engine says yes.
    let whileAuthorizing = Mutex<(@Sendable () -> Void)?>(nil)

    var currentEpoch: UInt64 { state.withLock { $0.epoch } }
    var events: Int { state.withLock { $0.events } }

    let stopSignal = StopSignal()

    /// A stop while the engine is stuck, so nobody calls `releaseAll`.
    func stop() {
        stopUnannounced()
        stopSignal.raise()
    }

    /// The moment in which nobody was told yet.
    func stopUnannounced() { state.withLock { $0.epoch += 1 } }
    func refuse(with error: ActionError) { state.withLock { $0.refusal = error } }

    func authorizeEvent(deadline: Moment, unless refusal: ActionError?) throws(ActionError) {
        whileAuthorizing.withLock { $0 }?()
        try state.withLock { state throws(ActionError) in
            if let refusal = state.refusal ?? refusal { throw refusal }
            state.events += 1
        }
    }

    func permit(_ plan: HumanGuard.Plan, deadline: Duration = .seconds(10), textsMustBeUnchanged: Bool = false) -> ActionPermit {
        ActionPermit(
            seat: Self.seat, window: WindowRef(pid: 200, windowID: 10), guardPlan: plan, epoch: 1,
            deadline: Moment(sinceOrigin: deadline), textsMustBeUnchanged: textsMustBeUnchanged, validity: self
        )
    }

    static let seat = SeatID(slot: 0, serial: 1)
    static let otherSeat = SeatID(slot: 1, serial: 2)
}
