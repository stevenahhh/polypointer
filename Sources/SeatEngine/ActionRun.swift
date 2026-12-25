@_spi(PermitMint) import SeatCore

/// The way of an action from its start to its receipt.
extension SeatEngine {
    /// Every path to a permit goes around this loop. Each round resolves the target afresh and
    /// then checks, with no await until the permit is minted: interruption, stop latch, lease,
    /// human focus, target identity and risk. A prompt of any kind starts a new round.
    func run(
        _ intent: Intent, seat: SeatID, window: WindowRef, declaredRisk: RiskLevel, action: LiveAction
    ) async -> ActionReceipt {
        var proximity: Proximity?
        var target: LateTarget?
        func finish(
            _ outcome: ActionReceipt.Outcome, _ backend: BackendKind? = nil,
            report: HumanGuard.Report? = nil, unreleased: Set<BackendKind> = []
        ) -> ActionReceipt {
            if outcome == .refused(.lookTooOld), let target { tooLate.insert(target) }
            return receipt(seat, intent, outcome, backend: backend, proximity: proximity, guardReport: report, unreleased: unreleased)
        }
        func stopped(_ cause: StopCause, _ backend: BackendKind? = nil, unreleased: Set<BackendKind> = []) -> ActionReceipt {
            finish(.stopped(cause, eventsPosted: action.validity.eventsPosted), backend, unreleased: unreleased)
        }

        var approvedRisk: RiskAssessment?
        var approvedTakeover: RiskAssessment?
        var prompts = 0
        var skipped: Set<BackendKind> = []
        var refusal: Refusal?
        /// The only backend the current rating holds for; nil when it holds for every one.
        var rated: BackendKind?
        /// Text is the only input that one backend inserts and another one types as keys.
        var mayRateForOne = intent.kind == .typeText
        while true {
            // Before the rating, because the target can change while the app is asked.
            if let tabs, await tabs.isUnselectedTab(window) {
                if let cause = action.interrupted { return stopped(cause) }
                return finish(.refused(.tabNotSelected))
            }
            // A rating can scroll the page, so a stop is looked for before it as well, also after a prompt.
            checkSession()
            if let cause = action.interrupted { return stopped(cause) }
            guard !isStopped, stopEpoch.current == action.validity.epoch else { return stopped(stopCause ?? .humanStop) }
            let before = freshContext(seat: seat, window: window)?.context
            proximity = before?.proximity
            guard let before, before.proximity != .sameWindow else { return finish(.refused(.wouldDivertHumanInput)) }
            let resolved: RiskAssessment
            switch await classify(intent, context: before, by: rated, action: action) {
            case .value(let assessment): resolved = assessment
            case .deadline: resolved = RiskAssessment(level: .unclassified)
            case .interrupted(let cause): return stopped(cause)
            }
            let assessed = RiskAssessment(
                level: max(resolved.level, declaredRisk), label: resolved.label, names: resolved.names, identity: resolved.identity,
                surroundings: resolved.surroundings, isNotProven: resolved.isNotProven, isUnnamed: resolved.isUnnamed,
                saves: resolved.saves, site: resolved.site, pageLoad: resolved.pageLoad, followsLink: resolved.followsLink
            )

            target = assessed.identity.map { LateTarget(window: window, intent: intent.kind, identity: $0) }

            // Admission: synchronous from here until the permit is minted or a prompt is shown.
            checkSession()
            if let cause = action.interrupted { return stopped(cause) }
            guard !isStopped, stopEpoch.current == action.validity.epoch else { return stopped(stopCause ?? .humanStop) }
            guard leasedWindow(for: seat) == window else { return finish(.refused(.leaseLost)) }
            let admitted = freshContext(seat: seat, window: window)
            proximity = admitted?.context.proximity
            guard let (context, mark) = admitted, context.proximity != .sameWindow else {
                return finish(.refused(.wouldDivertHumanInput))
            }
            // An answer about links ends as soon as another page, or another load of this one, is seen.
            if let load = assessed.pageLoad { keepLinks(in: load, for: seat) }
            if let ruledOut = resolved.refusal {
                // Typing can set off what inserting the same text does not, so the one backend that would act is
                // rated by itself. A fallback to another one is refused here again.
                var ignored: Refusal?
                guard ruledOut == .otherControl, mayRateForOne,
                      let choice = chooseBackend(intent, context: context, skipping: skipped, refusal: &ignored)
                else { return finish(.refused(ruledOut)) }
                (rated, mayRateForOne) = (choice.kind, false)
                continue
            }
            if let basis = approvedRisk ?? approvedTakeover {
                guard let identity = assessed.identity, identity == basis.identity,
                      assessed.surroundings.stillShows(basis.surroundings)
                else {
                    if assessed.surroundings.texts != nil, !assessed.surroundings.stillShows(basis.surroundings) {
                        remember(UnusedApproval(window: window, intent: intent.kind, label: basis.label), for: seat)
                    }
                    return finish(.refused(.approvalVoid))
                }
            }

            // Only here, after the checks for a stop and the lease, so that an answer never outlives them.
            if let approvedRisk, approvedRisk.linkSite != nil, let load = approvedRisk.pageLoad, assessed.pageLoad == load {
                allowLinks(in: load, for: seat)
            }
            let isAllowedLink = assessed.linkSite != nil && assessed.pageLoad.map { mayFollowLinks(in: $0, seat) } ?? false

            // Nobody is asked to approve what no backend can do.
            var unoffered = refusal
            if assessed.level > .safe, chooseBackend(intent, context: context, skipping: skipped, refusal: &unoffered) == nil {
                return finish(.refused(unoffered ?? .noBackend))
            }

            // An approval of an unknown target could never be honored, so neither prompt asks for one.
            // The same holds for a risky action whose surroundings cannot be read.
            let mayPrompt = assessed.identity != nil && prompts < EngineLimits.maxPromptsPerAction
            if assessed.level > .safe, !isAllowedLink, !(approvedRisk.map { $0.covers(assessed) } ?? false) {
                // An approval of it went unused before, and would again.
                if let target, tooLate.contains(target) { return finish(.refused(.lookTooOld)) }
                var ignored: Refusal?
                if mayRateForOne, assessed.identity != nil,
                   let choice = chooseBackend(intent, context: context, skipping: skipped, refusal: &ignored) {
                    (rated, mayRateForOne) = (choice.kind, false)
                    continue
                }
                guard mayPrompt else { return finish(.refused(.staleElement)) }
                guard assessed.surroundings.texts != nil else { return finish(.refused(.surroundingsUnknown)) }
                prompts += 1
                let reason = assessed.linkSite.map { ConfirmationReason.followLinks(site: $0) } ?? .risk(assessed.level)
                switch await confirm(reason, target: assessed, context: context, intent: intent, action: action) {
                case .approved: approvedRisk = assessed
                case .denied: return finish(.denied(reason))
                case .deniedBefore: return finish(.deniedBefore(reason))
                case .interrupted(let cause): return stopped(cause)
                }
                continue
            }

            guard let choice = chooseBackend(intent, context: context, skipping: skipped, refusal: &refusal) else {
                return finish(.refused(refusal ?? .noBackend))
            }
            if let only = rated, only != choice.kind {
                rated = nil
                continue
            }
            if choice.plan == .takeOverPointer, approvedTakeover == nil {
                guard mayPrompt else { return finish(.refused(.staleElement)) }
                prompts += 1
                switch await confirm(.pointerTakeover, target: assessed, context: context, intent: intent, action: action) {
                case .approved: approvedTakeover = assessed
                case .denied, .deniedBefore:
                    skipped.insert(choice.kind)
                    refusal = refusal ?? .needsPointerTakeover
                case .interrupted(let cause): return stopped(cause)
                }
                continue
            }

            let kind = choice.kind
            let backend = choice.backend
            action.validity.arm(since: mark, fits: Self.guardFit(
                intent: intent, context: context, backend: backend, plan: choice.plan, policy: guardPolicy
            ))
            hub.emit(.acting(seat, window, intent.kind, intent.target, kind))
            let deadline = clock.now + limits.actionTimeout
            let validity = action.validity
            let plan = choice.plan
            let textsMustBeUnchanged = approvedRisk != nil || approvedTakeover != nil || assessed.saves
            var raced = await bounded(action, until: deadline) { () -> Result<Delivery, ActionError> in
                let permit = ActionPermit(
                    seat: seat, window: window, guardPlan: plan, epoch: validity.epoch, deadline: deadline,
                    textsMustBeUnchanged: textsMustBeUnchanged, validity: validity
                )
                do throws(ActionError) {
                    return .success(try await backend.perform(intent, permit: permit))
                } catch {
                    return .failure(error)
                }
            }

            if case .value(let result) = raced {
                takeRequestedStop()
                let believed = Self.believed(result, refusal: validity.refusal, eventsPosted: validity.eventsPosted)
                if let cause = Self.cutCause(believed, interrupted: action.interrupted, focusLoss: validity.focusLoss) {
                    return stopped(cause, kind, unreleased: await endAndRelease(kind, seat: seat, window: window, action: action))
                }
                raced = .value(believed)
            }
            switch raced {
            case .value(.success(let delivery)):
                switch delivery.proof {
                case .verified(let seen): return finish(.done(seen), kind, report: delivery.guardReport)
                case .unverified(let seen): return finish(.uncertain(seen), kind, report: delivery.guardReport)
                }
            case .value(.failure(.notDispatched(let reason))) where validity.eventsPosted == 0:
                skipped.insert(kind)
                let isVoid = reason == .surroundingsChanged && approvedRisk != nil
                // Nobody was asked about a word that saves, so only the driver noticed that not everything was read.
                let isUnknown = reason == .surroundingsChanged && assessed.surroundings.texts == nil
                refusal = refusal ?? (isVoid ? .approvalVoid : isUnknown ? .surroundingsUnknown : Self.refusal(for: reason))
                continue
            case .value(.failure(.notDispatched)):
                let seen = Observation("backend reported nothing dispatched after \(validity.eventsPosted) authorized events")
                return finish(.uncertain(seen), kind, unreleased: await endAndRelease(kind, seat: seat, window: window, action: action))
            case .value(.failure(.dispatchedUnverified(let seen))):
                return finish(.uncertain(seen), kind, unreleased: await endAndRelease(kind, seat: seat, window: window, action: action))
            case .value(.failure(.deadline)):
                let unreleased = await endAndRelease(kind, seat: seat, window: window, action: action)
                return finish(.uncertain(Observation("permit deadline passed during dispatch")), kind, unreleased: unreleased)
            case .value(.failure(.stopped)):
                // A stop of the human would have interrupted the action, so there was none.
                let unreleased = await endAndRelease(kind, seat: seat, window: window, action: action)
                return finish(.uncertain(Observation("backend stopped by itself")), kind, unreleased: unreleased)
            case .deadline:
                let unreleased = await endAndRelease(kind, seat: seat, window: window, action: action)
                return finish(.uncertain(Observation("backend did not return before the deadline")), kind, unreleased: unreleased)
            case .interrupted(.seatClosed):
                return stopped(.seatClosed, kind)
            case .interrupted(let cause):
                // The interruption already sealed the permit; release what the backend may hold.
                return stopped(cause, kind, unreleased: await releaseAfterAction(kind, seat: seat, window: window))
            }
        }
    }

    /// What a backend's answer is worth when its permit refused an event or was never asked for one. Success is not believed,
    /// because the action did not run to its end, and `stopped` gives way to the real refusal. Whoever claims success
    /// may have acted, so no other backend tries again.
    static func believed(
        _ result: Result<Delivery, ActionError>, refusal: ActionError?, eventsPosted: Int
    ) -> Result<Delivery, ActionError> {
        switch result {
        case .success(let delivery):
            guard let refusal else {
                guard eventsPosted == 0, case .verified = delivery.proof else { return result }
                return .failure(.dispatchedUnverified(Observation("backend reported success without an authorized event")))
            }
            guard case .notDispatched = refusal else { return .failure(refusal) }
            return .failure(.dispatchedUnverified(Observation("backend reported success although the permit refused an event")))
        case .failure(.stopped): return refusal.map { .failure($0) } ?? result
        case .failure: return result
        }
    }

    /// Why the permit ended the action, or nil when it did not or when only the deadline passed. An
    /// interruption seals the permit, and a backend that is refused by the seal cannot tell a close
    /// from a passed deadline.
    static func cutCause(
        _ result: Result<Delivery, ActionError>, interrupted: StopCause?, focusLoss: StopCause?
    ) -> StopCause? {
        switch result {
        case .failure(.stopped), .failure(.deadline): interrupted ?? focusLoss
        case .success, .failure(.notDispatched), .failure(.dispatchedUnverified): nil
        }
    }

    /// Nil when the human may be in the window but that is not known. Backends and the guard policy
    /// need a context, so neither is ever asked about such a window.
    private func freshContext(seat: SeatID, window: WindowRef) -> (context: OfferContext, mark: HumanFocusMark)? {
        let trail = humanFocus.trail(since: nil)
        return Proximity(target: window, humanFocus: trail.current).map { proximity in
            (OfferContext(seat: seat, window: window, proximity: proximity), trail.mark)
        }
    }

    private func classify(
        _ intent: Intent, context: OfferContext, by backend: BackendKind?, action: LiveAction
    ) async -> Raced<RiskAssessment> {
        await bounded(action, until: clock.now + limits.actionTimeout) { [classifier] in
            await classifier.classify(intent, context: context, by: backend)
        }
    }

    private enum Confirmation { case approved, denied, deniedBefore, interrupted(StopCause) }

    private func confirm(
        _ reason: ConfirmationReason, target: RiskAssessment, context: OfferContext, intent: Intent, action: LiveAction
    ) async -> Confirmation {
        let request = ConfirmationRequest(
            seat: context.seat, window: context.window, intent: intent.kind, reason: reason, label: target.label,
            names: target.names, surroundings: target.surroundings, isNotProven: target.isNotProven, isUnnamed: target.isUnnamed,
            textsChangedAfterApproval: takeUnused(
                UnusedApproval(window: context.window, intent: intent.kind, label: target.label), for: context.seat
            )
        )
        let answer = await bounded(action, until: clock.now + limits.confirmationTimeout) { [gate] in
            await gate.decide(request)
        }
        switch answer {
        case .value(.approved): return .approved
        case .value(.deniedBefore): return .deniedBefore
        case .value(.denied), .deadline: return .denied
        case .interrupted(let cause): return .interrupted(cause)
        }
    }

    private static func refusal(for reason: NotDispatchedReason) -> Refusal? {
        switch reason {
        case .unsupported: nil
        case .staleElement, .surroundingsChanged: .staleElement
        case .textsNotCompared: .textsNotCompared
        case .lookTooOld: .lookTooOld
        case .commandGoesElsewhere: .commandGoesElsewhere
        case .otherControl: .otherControl
        case .ignoresBackgroundClicks: .ignoresBackgroundClicks
        case .clicksDisturbedPerson: .clicksDisturbedPerson
        case .windowTooLarge: .windowTooLarge
        case .noAnswer: .noAnswer
        case .tabNotSelected: .tabNotSelected
        case .tabBar: .tabBar
        case .ambiguousWindow: .ambiguousWindow
        case .permissionMissing: .permissionMissing
        case .humanPresent: .humanPresent
        case .leaseLost: .leaseLost
        }
    }

    func receipt(
        _ seat: SeatID, _ intent: Intent, _ outcome: ActionReceipt.Outcome, backend: BackendKind? = nil,
        proximity: Proximity? = nil, guardReport: HumanGuard.Report? = nil, unreleased: Set<BackendKind> = []
    ) -> ActionReceipt {
        ActionReceipt(
            seat: seat, intent: intent.kind, outcome: outcome, backend: backend,
            proximity: proximity, guardReport: guardReport, unreleased: unreleased
        )
    }
}

private extension RiskAssessment {
    /// The site when nothing but following a link is asked. What the agent itself calls risky asks every time.
    var linkSite: String? { followsLink && level == .unclassified ? site : nil }

    /// An approval of `self` also covers `other` when it is the same target, shown with the same
    /// label, at the same or a lower level. That includes a fallback to another backend, for example
    /// from inserted text to key events, because the prompt would have been the same. An approval that did not
    /// tell the person that the target is not proven does not count once it is not.
    func covers(_ other: RiskAssessment) -> Bool {
        identity != nil && identity == other.identity && label == other.label && names == other.names && level >= other.level
            && (isNotProven || !other.isNotProven)
    }
}
