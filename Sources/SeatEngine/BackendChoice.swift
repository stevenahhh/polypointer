import SeatCore

/// Which backend acts, and under which guard plan.
extension SeatEngine {
    struct Choice {
        let kind: BackendKind
        let backend: any InputBackend
        let plan: HumanGuard.Plan
    }

    func chooseBackend(
        _ intent: Intent, context: OfferContext, skipping skipped: Set<BackendKind>, refusal: inout Refusal?
    ) -> Choice? {
        for kind in Self.backendOrder(for: intent) where !skipped.contains(kind) {
            guard let backend = backends[kind], let offer = backend.offer(intent, context: context) else { continue }
            guard !isReleasing(kind, for: context.seat) else {
                refusal = refusal ?? .busy
                continue
            }
            guard let plan = guardPolicy.plan(for: offer, context: context) else {
                refusal = refusal ?? (offer.disturbances.contains(.systemCursor) ? .needsPointerTakeover : .wouldDivertHumanInput)
                continue
            }
            return Choice(kind: kind, backend: backend, plan: plan)
        }
        return nil
    }

    /// Whether the chosen plan also fits a place the human's focus moved to during the gesture: the
    /// backend is asked again for the new proximity and the policy must pick the same plan.
    static func guardFit(
        intent: Intent, context: OfferContext, backend: any InputBackend, plan: HumanGuard.Plan, policy: any GuardPolicy
    ) -> @Sendable (Proximity) -> Bool {
        { now in
            guard now != .sameWindow else { return false }
            guard now != context.proximity else { return true }
            let moved = OfferContext(seat: context.seat, window: context.window, proximity: now)
            guard let offer = backend.offer(intent, context: moved) else { return false }
            return policy.plan(for: offer, context: moved) == plan
        }
    }

    static func backendOrder(for intent: Intent) -> [BackendKind] {
        switch intent.kind {
        case .click, .hover, .pressKey, .scroll, .typeText:
            [.cdp, .accessibility, .processEvents, .pointerTakeover]
        case .html5Drag:
            [.cdp, .pointerTakeover]
        case .pointerDrag:
            [.pointerTakeover]
        }
    }
}
