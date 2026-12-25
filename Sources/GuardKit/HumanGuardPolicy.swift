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
