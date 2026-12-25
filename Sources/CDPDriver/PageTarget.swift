import SeatCore

/// What a look at the texts around the targets of an action answered, and what it takes to repeat it.
struct Look: Hashable, Sendable {
    static let notCompared = Look(texts: .notCompared)

    let texts: TextsLook
    var tokens: [String] = []
    /// What the last look before a key asked, which is repeated as a whole: the focus can move at any time.
    var focus: [JSONValue] = []
    var document: PageDocument?

    /// Of an action with two ends.
    func joined(with other: Look) -> Look {
        guard texts == .compared, other.texts == .compared else { return .notCompared }
        return Look(texts: .compared, tokens: tokens + other.tokens, document: document)
    }
}

extension Look {
    init(_ texts: TextsLook, at token: String, in document: PageDocument) {
        self.init(texts: texts, tokens: [token], document: document)
    }
}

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
        let look = try await lookAtTexts(of: ref.token, document, permit)
        try await event("DOM.scrollIntoViewIfNeeded", ["objectId": .string(handle)], holding: .nothing, look, permit)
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
        if let known = judged[target], known.identity != aim.judged || (use == .press && known.doubt != aim.doubt) {
            throw refused(.staleElement)
        }
        return aim
    }

    private func met(_ pointing: Pointing) throws(ActionError) -> Aim {
        switch pointing {
        case .met(let aim): return aim
        case .frame, .offscreen: throw refused(.unsupported)
        case .unknown: throw refused(.staleElement)
        case .other(let others):
            guard gesture.hasPosted else { throw refused(.staleElement) }
            let token = others.first?["token"]?.string ?? "unknown"
            throw .dispatchedUnverified(Observation(
                "the pointer moved there, but a press would now reach something else, \(token), so nothing was pressed"
            ))
        }
    }

    /// The focused element, which must be the one a classifier judged, if any did.
    func focused(_ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) -> String? {
        let focus: (token: String?, doubt: ElementSignals.Unproven?)
        do {
            focus = try await page.focus(in: document, until: limit(permit))
        } catch {
            throw failure(error)
        }
        if let known = judged[Target?.none], known.identity != focus.token || known.doubt != focus.doubt { throw refused(.staleElement) }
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
            pointing = try await page.confirm(
                aim, for: use, judged: known(aim.judged)?.identity, driver.host.verdicts, in: document, until: limit(permit)
            )
        } catch {
            throw failure(error)
        }
        var aim = try met(pointing)
        aim.look = Look(try compare(aim.around, of: aim.judged), at: aim.judged, in: document)
        return aim
    }

    /// Before the first event of every action, and again before text goes in. The pointer compares them once more in
    /// its own last look.
    func lookAtTexts(
        of token: String?, isAfterFocus: Bool = false, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Look {
        guard let token, known(token) != nil else { return .notCompared }
        let around = Around(try await read("around", [.string(token)], document, permit))
        return Look(try compare(around, of: token, isAfterFocus: isAfterFocus), at: token, in: document)
    }

    func lookAgain(_ look: Look, _ permit: borrowing ActionPermit) async throws(ActionError) {
        guard let document = look.document else { return }
        guard look.focus.isEmpty else {
            _ = try await confirmFocus(look.focus, of: look.tokens.first, document, permit)
            return
        }
        for token in look.tokens { _ = try await lookAtTexts(of: token, document, permit) }
    }

    /// The last look before a key. `arguments` are those of the reader: the focused element, whether the key enters no
    /// text, what was judged, and without a focused element the page itself.
    func confirmFocus(
        _ arguments: [JSONValue], of token: String?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> (condition: String?, look: Look) {
        let last = try await read("confirmFocus", arguments, document, permit)
        switch last["problem"]?.string {
        case nil where last["same"]?.bool == true: break
        case nil, "stale": throw refused(.staleElement)
        case "changed": throw refused(.surroundingsChanged)
        default: throw refused(.unsupported)
        }
        var look = Look.notCompared
        if let token {
            look = Look(try compare(Around(last), of: token), at: token, in: document)
        } else if arguments.last != .null {
            look = Look(texts: .compared, document: document)
        }
        look.focus = arguments
        return (last["condition"]?.string, look)
    }

    func known(_ token: String?) -> BrowserDriver.Judged? { judged.values.first { $0.identity == token } }

    /// An approval was given for a target among these texts and for nothing else. Only what a rating knows and what can
    /// be read is compared; anything else is said as it is, and then the permit decides.
    func compare(_ around: Around, of token: String?, isAfterFocus: Bool = false) throws(ActionError) -> TextsLook {
        guard let known = known(token) else { return .notCompared }
        guard around.stillFits(known.around, isAfterFocus: isAfterFocus) else {
            throw gesture.hasPosted ? .dispatchedUnverified(BrowserDriver.surroundingsChanged) : .notDispatched(.surroundingsChanged)
        }
        return known.areTextsKnown ? .compared : .notCompared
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
