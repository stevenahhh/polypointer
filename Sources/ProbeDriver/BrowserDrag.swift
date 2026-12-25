import AppKit

/// One HTML5 drag over the DevTools protocol, by the sequence that probe P3 found.
@MainActor
enum Drag {
    enum Route: String {
        case inPage, intoFrame, outOfFrame

        var start: CGPoint {
            self == .outOfFrame ? BrowserPages.Spot.inFrame(BrowserPages.Spot.card) : BrowserPages.Spot.card
        }
        var end: CGPoint {
            self == .intoFrame ? BrowserPages.Spot.inFrame(BrowserPages.Spot.zone) : BrowserPages.Spot.zone
        }
    }

    struct Outcome {
        var isTrusted = false
        var isIntact = false
        /// The page got exactly one `dragend`. Without it the page stays in the drag and no other one begins.
        var isEnded = false
        var problem = "none"
        var seconds = 0.0

        var isClean: Bool { isTrusted && isIntact && isEnded }
    }

    /// Throws when the frame is not in the process that its case is about: a cross-origin frame that shares
    /// the process of the page is another case, in which the browser refuses every drop.
    static func prepare(
        _ client: BrowserClient, _ page: GateBrowser.Page, frame: BrowserPages.Frame, emulatesFocus: Bool
    ) async throws {
        guard (page.frameSession != nil) == (frame == .crossOrigin) else {
            throw BrowserProbeError.unexpected("the frame of the page is not in the expected process")
        }
        try await client.call("Emulation.setFocusEmulationEnabled", ["enabled": emulatesFocus], session: page.session)
        for session in [page.session, page.frameSession].compactMap({ $0 }) {
            try await client.call("Input.setInterceptDrags", ["enabled": true], session: session)
        }
    }

    static func perform(_ route: Route, number: Int, _ client: BrowserClient, _ page: GateBrowser.Page) async -> Outcome {
        var outcome = Outcome()
        let payload = "drag \(number) 한글 \(UUID().uuidString)"
        let begin = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await client.evaluate("reset('\(payload)')", session: page.session, timeout: 2)
            try await drag(route, client, page)
            _ = try await client.evaluate("dropped()", session: page.session, timeout: 2)
            _ = try await client.evaluate("ended()", session: page.session, timeout: 2)
        } catch {
            outcome.problem = "\(error)"
        }
        outcome.seconds = ProcessInfo.processInfo.systemUptime - begin
        // Asked in any case: a drop that came although something failed is not a clean one.
        let seen = try? await client.evaluate("seen()", session: page.session, timeout: 2) as? [String: Any]
        let drops = seen?["drops"] as? [[String: Any]] ?? []
        outcome.isEnded = seen?["ends"] as? Int == 1
        guard drops.count == 1, let drop = drops.first, outcome.problem == "none" else {
            if drops.count > 1 { outcome.problem = "\(drops.count) drops" }
            return outcome
        }
        outcome.isTrusted = drop["trusted"] as? Bool == true && drop["inner"] as? Bool == (route == .intoFrame)
        outcome.isIntact = drop["data"] as? String == payload
        return outcome
    }

    private static func drag(_ route: Route, _ client: BrowserClient, _ page: GateBrowser.Page) async throws {
        let start = route.start, end = route.end, session = page.session
        func mouse(_ type: String, _ point: CGPoint, buttons: Int) async throws {
            try await client.call("Input.dispatchMouseEvent", [
                "type": type, "x": point.x, "y": point.y, "button": "left", "buttons": buttons,
                "clickCount": type == "mouseMoved" ? 0 : 1,
            ], session: session, timeout: 2)
        }
        let mark = client.mark
        var data: [String: Any] = ["items": [], "dragOperationsMask": 0]
        /// Ends the drag where it began: only the session of the frame that it came from can.
        func cancel() async throws {
            try await client.call(
                "Input.dispatchDragEvent", ["type": "dragCancel", "x": 0, "y": 0, "data": data],
                session: route == .outOfFrame ? page.frameSession ?? session : session, timeout: 2)
        }
        do {
            try await mouse("mousePressed", start, buttons: 1)
            for step in [8.0, 16.0] { try await mouse("mouseMoved", CGPoint(x: start.x + step, y: start.y), buttons: 1) }
            let begun = await client.first(from: mark, timeout: 2) { $0.method == "Input.dragIntercepted" }
            guard let begun, let given = begun.params["data"] as? [String: Any] else {
                throw BrowserProbeError.unanswered("no drag began")
            }
            data = given
            for type in ["dragEnter", "dragOver", "drop"] {
                try await client.call("Input.dispatchDragEvent", [
                    "type": type, "x": end.x, "y": end.y, "data": data,
                ], session: begun.session ?? session, timeout: 2)
            }
            try await mouse("mouseReleased", end, buttons: 0)
            // Within one process the drop ends the drag, and a cancel would end it twice. Between two it does not.
            if page.frameSession != nil { try await cancel() }
        } catch {
            // Otherwise the page stays inside the drag, and the next trial measures that.
            try? await mouse("mouseReleased", CGPoint(x: -10, y: -10), buttons: 0)
            try? await cancel()
            throw error
        }
    }
}
