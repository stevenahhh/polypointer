public enum HumanGuard {
    /// How the human is protected while a backend acts. Only the engine's guard policy
    /// chooses a plan; agent input never does.
    public enum Plan: Hashable, Sendable {
        case verifyOnly
        case holdKeys(budget: Duration)
        case borrowFocus(WindowRef, budget: Duration)
        case takeOverPointer
    }

    public enum Report: Hashable, Sendable {
        case clean
        case restored
        case violated(Set<Disturbance>)
    }
}

/// Picks the guard plan for an offer, or nil when no allowed plan covers its disturbances.
public protocol GuardPolicy: Sendable {
    func plan(for offer: Offer, context: OfferContext) -> HumanGuard.Plan?
}
