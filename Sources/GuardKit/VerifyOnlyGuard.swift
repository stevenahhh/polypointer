import CoreGraphics
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit

/// The right to post one click or scroll under the plan `verifyOnly`. It cannot be copied, and posting uses it up.
public struct EventTicket: ~Copyable, Sendable {
    /// Counts from the end of the last look at the target, because nothing looks again after the engine was asked.
    static let life = Duration.milliseconds(50)

    fileprivate let window: WindowRef
    fileprivate let canPress: Bool
    fileprivate let stop: StopCheck
    fileprivate let end: Moment
}

/// A click that the watchdog knows of, and that is not posted yet. The watchdog forgets it when this ends, whether
/// it was posted or not.
public struct PreparedClick: ~Copyable, Sendable {
    fileprivate let spot: WindowSpot
    fileprivate let id: HoldID
    fileprivate let holds: any HoldReporting

    /// For a stop before the press, after which the click must not be posted: the watchdog forgets it at once, or it would
    /// let go of a button that nobody pressed. Waits for nothing.
    public var forget: @Sendable () -> Void {
        { [holds, id] in holds.didRelease(id) }
    }

    /// For a stop once posting has begun: if the click hangs, the watchdog lets go soon. Waits for nothing.
    public var hurry: @Sendable () -> Void {
        { [holds, id] in holds.letGoSoon(id, within: .milliseconds(250)) }
    }

    deinit { holds.didRelease(id) }
}

/// The plan `verifyOnly`: events into the process of the leased window. It makes them itself, so a driver never holds
/// a button and never names a window that was not leased.
public struct VerifyOnlyGuard: Sendable {
    /// Longer than the action may take. A release of a button that was never pressed would be worse.
    private static let grace = Duration.seconds(1)

    private let person: any PersonInput
    private let hands: any ProcessHands
    private let holds: any HoldReporting
    private let clock: any EngineClock

    /// `tag` marks the events of this app.
    public init(tag: Int64, holds: any HoldReporting, clock: any EngineClock) {
        // At launch, before AppKit and an agent can be the first at the same time.
        _ = WindowEvents.isReady
        self.init(person: SystemPersonInput(), hands: SystemProcessHands(tag: tag), holds: holds, clock: clock)
    }

    init(person: any PersonInput, hands: any ProcessHands, holds: any HoldReporting, clock: any EngineClock) {
        (self.person, self.hands, self.holds, self.clock) = (person, hands, holds, clock)
    }

    /// Whether anybody would let go if this app died in the middle of a click.
    public var canClick: Bool { holds.isAvailable }

    /// Tells the watchdog. Look at the target once more after this, because it can take a moment.
    public func prepareClick(at spot: WindowSpot, _ permit: borrowing ActionPermit) async throws(ActionError) -> PreparedClick {
        let left = permit.deadline.sinceOrigin - clock.now.sinceOrigin
        guard let id = await holds.willHold(.button(0), in: .process(spot), for: max(.zero, left) + Self.grace) else {
            throw .notDispatched(.unsupported)
        }
        return PreparedClick(spot: spot, id: id, holds: holds)
    }

    /// The permit knows that the leased window is not the one that the person uses, and refuses when that is not known.
    /// This adds the keys and modifiers that they hold, because an app can ask the hardware for them, and then a click
    /// means something else. A button that they hold matters only for a press: the view could take it for its own, and
    /// what they drag could be dropped on something else. A release never asks. `texts` is the answer of the backend,
    /// since nothing here reads the texts around a target, and `lookedAt` is when it had compared them.
    public func authorize(
        _ permit: borrowing ActionPermit, texts: TextsLook, toPress: Bool, lookedAt: Moment
    ) throws(ActionError) -> EventTicket {
        guard permit.guardPlan == .verifyOnly else { throw .notDispatched(.unsupported) }
        let end = lookedAt + EventTicket.life
        guard clock.now < end else { throw .notDispatched(.surroundingsChanged) }
        guard isIdle(toPress: toPress) else { throw .notDispatched(.humanPresent) }
        try permit.authorize(texts: texts)
        return EventTicket(window: permit.window, canPress: toPress, stop: permit.stopCheck, end: end)
    }

    /// Presses and lets go, directly after each other. Nothing was posted if it throws.
    public func click(_ prepared: consuming PreparedClick, _ ticket: consuming EventTicket) throws(ActionError) {
        guard ticket.canPress else { throw .notDispatched(.unsupported) }
        guard let down = WindowEvents.leftButton(isDown: true, at: prepared.spot),
              let up = WindowEvents.leftButton(isDown: false, at: prepared.spot)
        else { throw .notDispatched(.unsupported) }
        try post([down, up], at: prepared.spot, ticket)
    }

    public func scroll(lines: Int, at spot: WindowSpot, _ ticket: consuming EventTicket) throws(ActionError) {
        guard let event = WindowEvents.scroll(lines: lines, at: spot) else { throw .notDispatched(.unsupported) }
        try post([event], at: spot, ticket)
    }

    /// False also when it is not known.
    private func isIdle(toPress: Bool) -> Bool { (toPress ? person.isPressing : person.isPressingKey) == false }

    private func post(_ events: [CGEvent], at spot: WindowSpot, _ ticket: consuming EventTicket) throws(ActionError) {
        guard spot.window == ticket.window else { throw .notDispatched(.leaseLost) }
        guard hands.processStart(spot.window.pid) == spot.start else { throw .notDispatched(.staleElement) }
        guard clock.now < ticket.end else { throw .notDispatched(.surroundingsChanged) }
        guard isIdle(toPress: ticket.canPress) else { throw .notDispatched(.humanPresent) }
        // Directly before the event, with nothing between them that can wait.
        guard !ticket.stop.isStopped else { throw .stopped }
        for event in events { hands.post(event, to: spot.window.pid) }
    }
}
