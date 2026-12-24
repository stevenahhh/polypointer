import SeatCore

/// Where an action goes: it finds the target and checks it again right before the event that matters.
extension PageAction {
    /// Finds the target and a point where the pointer reaches it and nothing else, after scrolling it
    /// into view if that is needed.
    func reachable(
        _ target: Target, for use: PointerUse = .press, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Aim {
        if let aim = try await aim(at: target, for: use, document, permit) { return aim }
        guard case .element(let ref) = target, let handle = try await handle(of: ref.token, document, permit) else {
            throw refused(.staleElement)
        }
        try await checkBinding(document, permit)
        try await event("DOM.scrollIntoViewIfNeeded", ["objectId": .string(handle)], holding: .nothing, permit)
        guard let aim = try await aim(at: target, for: use, document, permit) else { throw refused(.unsupported) }
        return aim
    }

    /// Nil when the target is outside of the visible part of the page.
    func aim(
        at target: Target, for use: PointerUse, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Aim? {
        let pointing: Pointing
        do {
            guard let spec = try await driver.spec(of: target, on: page, document, in: window, until: limit(permit)) else {
                throw refused(.unsupported)
            }
            guard !spec.isEmpty else { throw refused(.staleElement) }
            pointing = try await page.point(at: spec, for: use, driver.host.verdicts, in: document, until: limit(permit))
        } catch let error as ActionError {
            throw error
        } catch {
            throw failure(error as? CDPFailure ?? .failed)
        }
        if case .offscreen = pointing { return nil }
        let aim = try met(pointing)
        if let known = judged[target], known.identity != aim.judged { throw refused(.staleElement) }
        // Several controls act only together with a judgement that knew all of them.
        if use == .press, judged[target]?.also.map(\.identity) ?? [] != aim.also { throw refused(.staleElement) }
        return aim
    }

    private func met(_ pointing: Pointing) throws(ActionError) -> Aim {
        switch pointing {
        case .met(let aim): return aim
        case .frame, .offscreen: throw refused(.unsupported)
        case .unknown: throw refused(.staleElement)
        case .other(let others):
            guard gesture.hasPosted else { throw refused(.staleElement) }
            let tokens = others.compactMap { $0["token"]?.string }.joined(separator: " and ")
            throw .dispatchedUnverified(Observation(
                "the pointer moved there, but a press would now reach something else, \(tokens), so nothing was pressed"
            ))
        }
    }

    /// The focused element, which must be the one a classifier judged, if any did.
    func focused(_ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) -> String? {
        let focus: (token: String?, isKnown: Bool)
        do {
            focus = try await page.focus(in: document, until: limit(permit))
        } catch {
            throw failure(error)
        }
        guard focus.isKnown else { throw refused(.staleElement) }
        if let known = judged[Target?.none], known.identity != focus.token { throw refused(.staleElement) }
        return focus.token
    }

    func layout(_ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) -> PageLayout? {
        do {
            return try await PageLayout.read(page, document, frame: driver.frame(of: window), until: limit(permit))
        } catch {
            throw failure(error)
        }
    }

    func handle(
        of token: String, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> String? {
        do {
            return try await page.handle("element", [.string(token)], in: document, until: limit(permit))
        } catch {
            throw failure(error)
        }
    }

    /// The last look before the event that matters: the same window, the same page, the same document,
    /// and at that point still the same element and nothing else. Only the event itself comes after it.
    @discardableResult
    func confirm(
        _ aim: Aim, for use: PointerUse = .press, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Aim {
        try await checkBinding(document, permit)
        let pointing: Pointing
        do {
            pointing = try await page.confirm(aim, for: use, driver.host.verdicts, in: document, until: limit(permit))
        } catch {
            throw failure(error)
        }
        let aim = try met(pointing)
        try compare(aim.around, of: aim.judged)
        return aim
    }

    /// For input that goes to the focus. The pointer compares them in its own last look.
    func checkSurroundings(of token: String?, _ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) {
        guard let token, judged.values.contains(where: { $0.identity == token }) else { return }
        try compare([Around(try await read("around", [.string(token)], document, permit))], of: token)
    }

    /// An approval was given for a target among these texts and for nothing else.
    private func compare(_ around: [Around], of token: String) throws(ActionError) {
        guard let known = judged.values.first(where: { $0.identity == token }) else { return }
        let before = [known.around] + known.also.map(\.around)
        if !around.isEmpty, zip(around, before).allSatisfy({ $0.stillFits($1) }) { return }
        // Nothing in the core says this before the first event; a missing element looks the same there.
        throw gesture.hasPosted ? .dispatchedUnverified(BrowserDriver.surroundingsChanged) : .notDispatched(.staleElement)
    }

    func checkBinding(_ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) {
        guard let frame = driver.frame(of: window) else { throw refused(.leaseLost) }
        let isSame: Bool
        do {
            let isInPlace = try await page.isStill(at: frame, until: limit(permit))
            let isShown = try await page.isShowing(document, until: limit(permit))
            isSame = isInPlace && isShown
        } catch {
            throw failure(error)
        }
        guard isSame else { throw refused(.staleElement) }
    }
}
