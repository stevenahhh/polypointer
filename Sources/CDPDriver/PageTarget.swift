import SeatCore

/// Where an action goes: it finds the target and checks it again right before the event that matters.
extension PageAction {
    /// Where and at what the pointer aims.
    struct Aim {
        let token: String
        let x: Double
        let y: Double
        let isDraggable: Bool
        let isSecure: Bool
    }

    /// Finds the target and a point where the pointer reaches it, after scrolling it into view if
    /// that is needed.
    func reachable(
        _ target: Target, _ document: PageDocument, _ permit: borrowing ActionPermit, exact: Bool = false
    ) async throws(ActionError) -> Aim {
        if let aim = try await aim(at: target, document, permit, exact: exact) { return aim }
        guard case .element(let ref) = target, let handle = try await handle(of: ref.token, document, permit) else {
            throw refused(.staleElement)
        }
        try await checkBinding(document, permit)
        try await event("DOM.scrollIntoViewIfNeeded", ["objectId": .string(handle)], holding: .nothing, permit)
        guard let aim = try await aim(at: target, document, permit, exact: exact) else { throw refused(.unsupported) }
        return aim
    }

    /// Nil when the target is outside of the visible part of the page. `exact` takes the element at a
    /// point itself instead of the button or link around it.
    func aim(
        at target: Target, _ document: PageDocument, _ permit: borrowing ActionPermit, exact: Bool
    ) async throws(ActionError) -> Aim? {
        let spec: JSONValue
        switch target {
        case .element(let ref):
            guard ref.token.hasPrefix(document.nonce + "-") else { throw refused(.staleElement) }
            spec = ["token": .string(ref.token)]
        case .point(let point):
            guard let place = try await layout(document, permit)?.pagePoint(point) else { throw refused(.unsupported) }
            spec = ["x": .number(place.x), "y": .number(place.y)]
        }
        let found = try await read("aim", [spec, .bool(exact)], document, permit)
        switch found["problem"]?.string {
        case nil: break
        case "offscreen": return nil
        case "covered": throw refused(.unsupported)
        default: throw refused(.staleElement)
        }
        guard let token = found["token"]?.string, let x = found["x"]?.number, let y = found["y"]?.number,
              let frame = found["frame"]?.string
        else { throw refused(.unsupported) }
        if let known = judged[target], known != found["judged"]?.string { throw refused(.staleElement) }
        guard allows(frame: frame) else { throw refused(.unsupported) }
        return Aim(
            token: token, x: x, y: y, isDraggable: found["draggable"]?.bool ?? false, isSecure: found["secure"]?.bool ?? true
        )
    }

    func allows(frame: String) -> Bool {
        switch frame {
        case "none": true
        case "sameSite": driver.host.verdicts.sameSiteFrame == .go
        default: driver.host.verdicts.crossOriginFrame == .go
        }
    }

    /// The focused element, which must be the one a classifier judged, if any did.
    func focused(_ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) -> String? {
        let token = try await read("signals", [.null], document, permit)["token"]?.string
        if let known = judged[Target?.none], known != token { throw refused(.staleElement) }
        return token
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

    /// The last look before the event that matters: the same window, the same page, the same
    /// document, and at that point still the same element. Only the event itself comes after it.
    func confirm(_ aim: Aim?, _ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) {
        try await checkBinding(document, permit)
        let spec: [JSONValue] = aim.map { [.string($0.token), .number($0.x), .number($0.y)] } ?? [.null, .null, .null]
        guard try await read("confirm", spec, document, permit)["problem"] == nil else { throw refused(.staleElement) }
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
