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

/// The plan `verifyOnly`, for a backend that posts events.
public struct VerifyOnlyGuard: Sendable {
    private let person: any PersonInput

    public init(person: any PersonInput) { self.person = person }

    /// Call it before every event instead of `permit.authorize()`. The permit knows that the leased window is
    /// not the one that the person uses, and refuses when that is not known. This adds their hands: a button,
    /// key or modifier that they hold can change what an event does, so nothing is posted while they hold one
    /// or while that is not known. Letting go of what the backend itself pressed needs no permission.
    public func authorize(_ permit: borrowing ActionPermit) throws(ActionError) {
        guard permit.guardPlan == .verifyOnly else { throw .notDispatched(.unsupported) }
        guard person.isPressing == false else { throw .notDispatched(.humanPresent) }
        try permit.authorize()
    }
}
