import CoreGraphics
import SeatCore

/// Chooses how the person is protected while a backend acts.
public struct HumanGuardPolicy: GuardPolicy {
    public init() {}

    public func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan? {
        if offer.disturbances.isEmpty { return .verifyOnly }
        // Everything else that it disturbs is part of what the person approves.
        if offer.disturbances.contains(.systemCursor) { return .takeOverPointer }
        // The only place that refuses `borrowFocus` and `holdKeys`. Without a plan the engine refuses with
        // `wouldDivertHumanInput` before anything happens.
        return nil
    }
}

/// The right to post one event under the plan `verifyOnly`. It cannot be copied, and posting uses it up.
public struct EventTicket: ~Copyable, Sendable {
    /// So that nothing can come between the question and the event.
    static let life = Duration.milliseconds(50)

    fileprivate let window: WindowRef
    fileprivate let isHeld: Bool
    fileprivate let stop: StopCheck
    fileprivate let end: Moment
}

/// The plan `verifyOnly`, for a backend that posts events to the process of the leased window.
public struct VerifyOnlyGuard: Sendable {
    private let person: any PersonInput
    private let hands: any ProcessHands
    private let clock: any EngineClock

    /// `tag` marks the events of this app.
    public init(tag: Int64, clock: any EngineClock) {
        self.init(person: SystemPersonInput(), hands: SystemProcessHands(tag: tag), clock: clock)
    }

    init(person: any PersonInput, hands: any ProcessHands, clock: any EngineClock) {
        (self.person, self.hands, self.clock) = (person, hands, clock)
    }

    /// The permit knows that the leased window is not the one that the person uses, and refuses when that is
    /// not known. This adds their hands: a button, key or modifier that they hold can change what an event
    /// does, so nothing is posted while they hold one or while that is not known. An event that presses
    /// needs the `hold` with which the watchdog answered.
    public func authorize(_ permit: borrowing ActionPermit, hold: HoldID? = nil) throws(ActionError) -> EventTicket {
        guard permit.guardPlan == .verifyOnly else { throw .notDispatched(.unsupported) }
        // Until the driver can say here that it compared them, nobody has.
        guard !permit.textsMustBeUnchanged else { throw .notDispatched(.surroundingsChanged) }
        guard person.isPressing == false else { throw .notDispatched(.humanPresent) }
        try permit.authorize()
        return EventTicket(window: permit.window, isHeld: hold != nil, stop: permit.stopCheck, end: clock.now + EventTicket.life)
    }

    /// Posts the event to the process of the leased window. This event was not posted if it throws.
    public func post(_ event: CGEvent, _ ticket: consuming EventTicket) throws(ActionError) {
        guard event.isFromPrivateSource else { throw .notDispatched(.unsupported) }
        switch event.kind {
        case .press where !ticket.isHeld: throw .notDispatched(.unsupported)
        // It needs no permission, so it has a way of its own.
        case .release, .unlisted: throw .notDispatched(.unsupported)
        case .press, .move, .scroll: break
        }
        guard clock.now < ticket.end, person.isPressing == false else { throw .notDispatched(.humanPresent) }
        // Directly before the event, with nothing between them that can wait.
        guard !ticket.stop.isStopped else { throw .stopped }
        hands.post(event, to: ticket.window.pid)
    }

    /// Lets go of what a posted event pressed, unless the person holds it by now. Tell the watchdog afterwards.
    public func letGo(_ input: HeldInput, in sink: InputSink) {
        if !person.holds(input) { hands.letGo(input, in: sink) }
    }
}
