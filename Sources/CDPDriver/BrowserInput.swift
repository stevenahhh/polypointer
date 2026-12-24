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

    /// What a receipt says when the texts around the target changed after it was judged.
    public static let surroundingsChanged = Observation(
        "the texts around the target changed since it was judged, so the action was not completed"
    )

    /// What a receipt says when the target changed while the button was down.
    public static let releasedOutside = Observation(
        "the target changed while the button was down, so the button was let go outside of the page and nothing was clicked; "
            + "a script of the page that acts on the press itself may have run"
    )

    /// The same for a key that acts when it goes up.
    public static let keyLetGo = Observation(
        "the target changed while the key was down, so the key was let go without pressing the target; "
            + "a script of the page that acts on the key itself may have run"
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
