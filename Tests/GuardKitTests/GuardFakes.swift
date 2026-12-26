import CoreGraphics
import Dispatch
@_spi(PermitMint) import SeatCore
import Synchronization
import SystemKit
@testable import GuardKit

/// Real events that nobody posts.
extension CGEvent {
    static var move: CGEvent { mouse(.mouseMoved) }
    static var drag: CGEvent { mouse(.leftMouseDragged) }
    static var late: CGEvent { mouse(.otherMouseDragged) }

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
