import SeatCore

extension BrowserDriver: InputBackend {
    public var kind: BackendKind { .cdp }

    public func offer(_ intent: Intent, context: OfferContext) -> Offer? {
        guard drives(context.window) else { return nil }
        let features = self.features(of: context.window)
        switch intent {
        case .drag(_, _, let kind, _):
            guard kind == .html5, host.verdicts.coveredDrag == .go,
                  features?.isSuperset(of: [.interceptDrags, .dispatchDrags]) ?? true
            else { return nil }
        case .typeText:
            guard features?.contains(.insertText) ?? true else { return nil }
        case .click, .hover, .pressKey, .scroll: break
        }
        // Only a window of another app than the person's was measured. In the same app, input to a
        // page might make its window the key window, so say so until it is measured.
        return Offer(disturbances: context.proximity == .otherApp ? [] : [.keyWindow])
    }

    /// What a receipt says when nothing was pressed because the texts around the target changed.
    public static let surroundingsChanged = Observation(
        "the pointer moved there, but the texts around the target changed since it was judged, so nothing was pressed"
    )

    public func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        let window = permit.window
        let judged = takeJudged(in: window)
        let page: PageSession
        do {
            page = try await self.page(of: window, rebinding: false, until: min(permit.deadline, host.clock.now + Self.readTimeout))
        } catch {
            switch error {
            case .windowGone: throw .notDispatched(.leaseLost)
            case .replaced: throw .notDispatched(.staleElement)
            case .ambiguous, .noPage, .unreachable: throw .notDispatched(.unsupported)
            }
        }
        let gesture = host.held.begin(seat: permit.seat, on: page)
        defer { host.held.end(gesture) }
        let action = PageAction(driver: self, page: page, gesture: gesture, window: window, judged: judged)
        return Delivery(proof: try await action.run(intent, permit: permit), guardReport: .clean)
    }

    public func releaseAll(seat: SeatID) async { await host.held.releaseAll(seat: seat) }
}
