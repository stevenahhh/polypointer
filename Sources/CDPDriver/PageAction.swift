import Foundation
import SeatCore
import SystemKit

/// One action in one page: it finds the target, posts the events and reads back what they did.
/// Whatever it still holds when it ends is released by the caller.
struct PageAction: Sendable {
    private static let commandTimeout = Duration.seconds(3)
    /// How long the page gets to react when nothing tells what to expect.
    private static let settleTime = Duration.seconds(1)
    private static let expectTime = Duration.seconds(3)
    private static let maxTextBytes = 1 << 20

    let driver: BrowserDriver
    let page: PageSession
    let gesture: HeldInput.Gesture
    let window: WindowRef
    /// What a classifier was told about the targets. An approval holds for that and nothing else.
    let judged: [Target?: String]

    private var clock: any EngineClock { driver.host.clock }
    private var held: HeldInput { driver.host.held }

    /// Where and at what the pointer aims.
    private struct Aim {
        let token: String
        let x: Double
        let y: Double
        let isDraggable: Bool
        let isSecure: Bool
    }

    func run(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Proof {
        let document: PageDocument
        do {
            document = try await page.document(until: limit(permit))
        } catch {
            throw failure(error)
        }
        switch intent {
        case .click(let target, let expect):
            return try await click(target, expect, document, permit)
        case .hover(let target):
            return try await hover(target, document, permit)
        case .typeText(let text, let target):
            return try await type(text, target, document, permit)
        case .pressKey(let press, let expect):
            return try await pressKey(press, expect, document, permit)
        case .scroll(let target, let dx, let dy):
            return try await scroll(target, dx, dy, document, permit)
        case .drag(let from, let to, .html5, let expect):
            return try await drag(from, to, expect, document, permit)
        case .drag:
            throw .notDispatched(.unsupported)
        }
    }

    // MARK: Actions

    private func click(
        _ target: Target, _ expect: Condition?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        let aim = try await reachable(target, document, permit)
        try await arm(aim.token, "click", expect, document, permit)
        try await mouse("mouseMoved", aim.x, aim.y, holding: .nothing, permit)
        try await confirm(aim, document, permit)
        try await mouse("mousePressed", aim.x, aim.y, holding: .button, permit)
        try await mouse("mouseReleased", aim.x, aim.y, holding: .nothing, permit)
        return try await proof(of: "click", expect, document, permit)
    }

    private func hover(
        _ target: Target, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        let aim = try await reachable(target, document, permit)
        try await arm(aim.token, "mousemove", nil, document, permit)
        try await confirm(aim, document, permit)
        try await mouse("mouseMoved", aim.x, aim.y, holding: .nothing, permit)
        return try await proof(of: "pointer", nil, document, permit)
    }

    private func type(
        _ text: String, _ target: Target?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        guard page.features.contains(.insertText), !text.isEmpty, text.utf8.count <= Self.maxTextBytes else {
            throw .notDispatched(.unsupported)
        }
        var token: String?
        if let target {
            let aim = try await reachable(target, document, permit)
            guard !aim.isSecure else { throw refused(.unsupported) }
            token = aim.token
            guard let handle = try await handle(of: aim.token, document, permit) else { throw refused(.staleElement) }
            try await event("DOM.focus", ["objectId": .string(handle)], holding: .nothing, permit)
        } else {
            token = try await focused(document, permit)
        }
        try await checkBinding(document, permit)
        let prepared = try await read("prepareText", [token.map { .string($0) } ?? .null, .string(text)], document, permit)
        switch prepared["problem"]?.string {
        case nil: break
        case "unfocused" where target != nil, "stale": throw refused(.staleElement)
        default: throw refused(.unsupported)
        }
        try await event("Input.insertText", ["text": .string(text)], holding: .nothing, permit)
        let arrived = try await settled(
            "untilText", checking: "textArrived", for: Self.settleTime, document, permit, isDone: { $0.bool == true }
        )
        switch arrived {
        case .answer(let isThere) where isThere.bool == true: return .verified(Observation("the field holds the expected text"))
        case .answer: return .unverified(Observation("the text was sent, but the field does not hold exactly the expected text"))
        case .pageChanged, .silent: return .unverified(Observation("the text was sent, but the field could not be read back"))
        }
    }

    private func pressKey(
        _ press: KeyPress, _ expect: Condition?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        guard let stroke = KeyTable.stroke(for: press) else { throw .notDispatched(.unsupported) }
        _ = try await focused(document, permit)
        try await arm(nil, "keydown", expect, document, permit)
        try await confirm(nil, document, permit)
        // Asked last: the page can move the focus into a password field at any time.
        let focus = try await read("focusProblem", [.bool(!stroke.entersText)], document, permit)
        guard focus["problem"] == nil else { throw refused(.unsupported) }
        try await event("Input.dispatchKeyEvent", stroke.down, holding: .key(stroke.up), permit)
        try await event("Input.dispatchKeyEvent", stroke.up, holding: .nothing, permit)
        return try await proof(of: "key", expect, document, permit)
    }

    private func scroll(
        _ target: Target, _ dx: Double, _ dy: Double, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { throw .notDispatched(.unsupported) }
        let aim = try await reachable(target, document, permit)
        guard let layout = try await layout(document, permit) else { throw refused(.unsupported) }
        try await checkBinding(document, permit)
        _ = try await read("armScroll", [.number(aim.x), .number(aim.y)], document, permit)
        try await event("Input.dispatchMouseEvent", [
            "type": "mouseWheel", "x": .number(aim.x), "y": .number(aim.y),
            "deltaX": .number(dx / layout.zoom), "deltaY": .number(dy / layout.zoom),
        ], holding: .nothing, permit)
        let moved = try await settled(
            "untilScrolled", checking: "scrolled", for: Self.settleTime, document, permit, isDone: { $0.bool == true }
        )
        if case .answer(let didMove) = moved, didMove.bool == true { return .verified(Observation("the scroll position changed")) }
        return .unverified(Observation("the wheel was turned, but no scroll position changed"))
    }

    private func drag(
        _ from: Target, _ to: Target, _ expect: Condition?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        guard driver.host.verdicts.coveredDrag == .go, page.features.isSuperset(of: [.interceptDrags, .dispatchDrags]) else {
            throw .notDispatched(.unsupported)
        }
        _ = try await reachable(to, document, permit, exact: true)
        let start = try await reachable(from, document, permit)
        // Bringing one end into view can move the other one out of it.
        let end = try await aim(at: to, document, permit, exact: true)
        guard let end, start.isDraggable else { throw refused(.unsupported) }

        try await arm(end.token, "drop", expect, document, permit)
        let interception = try held.prepare("Input.setInterceptDrags", ["enabled": true], holding: .interception, by: gesture)
        try await answered(interception, permit)
        let drags = page.connection.nextDrag(in: page.session)
        try await mouse("mouseMoved", start.x, start.y, holding: .interception, permit)
        try await confirm(start, document, permit)
        try await mouse("mousePressed", start.x, start.y, holding: .drag, permit)
        // Two moves: the first passes the distance at which the browser takes it for a drag.
        let length = max(hypot(end.x - start.x, end.y - start.y), 1)
        for step in [10.0, 20.0] {
            let part = min(step / length, 1)
            try await mouse(
                "mouseMoved", start.x + (end.x - start.x) * part, start.y + (end.y - start.y) * part,
                isPressed: true, holding: .drag, permit
            )
        }
        guard let data = await page.connection.first(of: drags, in: page.session, until: limit(permit)).flatMap(Self.withoutFiles) else {
            throw .dispatchedUnverified(Observation("the button was pressed and moved, but the page started no drag"))
        }
        try await dragEvent("dragEnter", end, data, permit)
        try await dragEvent("dragOver", end, data, permit)
        try await confirm(end, document, permit)
        try await dragEvent("drop", end, data, permit)
        try await mouse("mouseReleased", end.x, end.y, holding: .interception, permit)
        return try await proof(of: "drop", expect, document, permit)
    }

    /// Chrome lets a page read the files named in a drop. A page has no business naming any.
    private static func withoutFiles(_ data: JSONValue) -> JSONValue? {
        guard case .object(var fields) = data else { return nil }
        fields["files"] = nil
        return .object(fields)
    }

    private func dragEvent(_ type: String, _ aim: Aim, _ data: JSONValue, _ permit: borrowing ActionPermit) async throws(ActionError) {
        try await event(
            "Input.dispatchDragEvent", ["type": .string(type), "x": .number(aim.x), "y": .number(aim.y), "data": data],
            holding: .drag, permit
        )
    }

    // MARK: Targets

    /// Finds the target and a point where the pointer reaches it, after scrolling it into view if
    /// that is needed.
    private func reachable(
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
    private func aim(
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

    private func allows(frame: String) -> Bool {
        switch frame {
        case "none": true
        case "sameSite": driver.host.verdicts.sameSiteFrame == .go
        default: driver.host.verdicts.crossOriginFrame == .go
        }
    }

    /// The focused element, which must be the one a classifier judged, if any did.
    private func focused(_ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) -> String? {
        let token = try await read("signals", [.null], document, permit)["token"]?.string
        if let known = judged[Target?.none], known != token { throw refused(.staleElement) }
        return token
    }

    private func layout(_ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) -> PageLayout? {
        do {
            return try await PageLayout.read(page, document, frame: driver.frame(of: window), until: limit(permit))
        } catch {
            throw failure(error)
        }
    }

    private func handle(
        of token: String, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> String? {
        do {
            return try await page.handle(of: token, in: document, until: limit(permit))
        } catch {
            throw failure(error)
        }
    }

    // MARK: Checks

    private func arm(
        _ token: String?, _ kind: String, _ expect: Condition?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) {
        let armed = try await read(
            "arm", [token.map { .string($0) } ?? .null, .string(kind), expect.map(BrowserDriver.value) ?? .null], document, permit
        )
        guard armed["problem"] == nil else { throw refused(.staleElement) }
    }

    /// The last look before the event that matters: the same window, the same page, the same
    /// document, and at that point still the same element. Only the event itself comes after it.
    private func confirm(_ aim: Aim?, _ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) {
        try await checkBinding(document, permit)
        let spec: [JSONValue] = aim.map { [.string($0.token), .number($0.x), .number($0.y)] } ?? [.null, .null, .null]
        guard try await read("confirm", spec, document, permit)["problem"] == nil else { throw refused(.staleElement) }
    }

    private func checkBinding(_ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) {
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

    // MARK: Events

    private func mouse(
        _ type: String, _ x: Double, _ y: Double, isPressed: Bool = false, holding hold: HeldInput.Hold,
        _ permit: borrowing ActionPermit
    ) async throws(ActionError) {
        let isButton = type != "mouseMoved"
        try await event("Input.dispatchMouseEvent", [
            "type": .string(type), "x": .number(x), "y": .number(y), "button": isButton || isPressed ? "left" : "none",
            "buttons": type == "mousePressed" || isPressed ? 1 : 0, "clickCount": isButton ? 1 : 0,
        ], holding: hold, permit)
    }

    private func event(
        _ method: String, _ params: JSONValue, holding hold: HeldInput.Hold, _ permit: borrowing ActionPermit
    ) async throws(ActionError) {
        let call = try held.post(method, params, holding: hold, by: gesture, permit: permit)
        try await answered(call, permit)
    }

    private func answered(_ call: CDPCall, _ permit: borrowing ActionPermit) async throws(ActionError) {
        do {
            _ = try await page.connection.answer(to: call, until: limit(permit))
        } catch {
            throw failure(error)
        }
    }

    private func read(
        _ method: String, _ arguments: [JSONValue], _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> JSONValue {
        do {
            return try await page.read(method, arguments, in: document, until: limit(permit))
        } catch {
            throw failure(error)
        }
    }

    private func limit(_ permit: borrowing ActionPermit) -> Moment { min(permit.deadline, clock.now + Self.commandTimeout) }

    // MARK: Errors

    /// Before the first event nothing happened and the engine may try another way. After it, the
    /// action may have had an effect, whatever went wrong.
    private func refused(_ reason: NotDispatchedReason) -> ActionError {
        guard gesture.hasPosted else { return .notDispatched(reason) }
        return .dispatchedUnverified(Observation(
            "the target changed or could not be checked after the first event; the action was not completed"
        ))
    }

    private func failure(_ failure: CDPFailure) -> ActionError {
        guard gesture.hasPosted else {
            return .notDispatched(failure == .documentGone || failure == .targetGone ? .staleElement : .unsupported)
        }
        let seen = switch failure {
        case .targetGone: "the page closed or crashed, or its connection ended, during the action"
        case .documentGone: "the page navigated during the action"
        case .noAnswer: "the browser did not answer an event in time"
        case .notSent, .unknownCommand, .invalidParameters, .failed: "the browser refused a command during the action"
        }
        return .dispatchedUnverified(Observation(seen))
    }

    // MARK: Proof

    private enum Settled {
        case answer(JSONValue)
        /// The page navigated.
        case pageChanged
        /// The page closed, crashed, does not answer, or navigated before the event was seen to arrive.
        case silent
    }

    /// Waits in the page until `wait` answers, and asks `check` once when the time is over.
    private func settled(
        _ wait: String, checking check: String, for time: Duration, _ document: PageDocument,
        _ permit: borrowing ActionPermit, isDone: (JSONValue) -> Bool
    ) async throws(ActionError) -> Settled {
        let id = UUID().uuidString
        do {
            // Asked at once as well: a page that navigates soon could not answer later.
            let first = try await page.read(check, in: document, until: limit(permit))
            if isDone(first) { return .answer(first) }
            do {
                return .answer(try await page.read(wait, [.string(id)], in: document, until: min(permit.deadline, clock.now + time)))
            } catch .noAnswer {
                page.cancelWait(id, in: document)
                return .answer(try await page.read(check, in: document, until: limit(permit)))
            } catch .documentGone {
                return first["arrived"]?.bool == true ? .pageChanged : .silent
            }
        } catch {
            return .silent
        }
    }

    private func proof(
        of name: String, _ expect: Condition?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        let time = expect == nil ? Self.settleTime : Self.expectTime
        let settled = try await settled("untilProof", checking: "proof", for: time, document, permit) { $0["by"]?.string != nil }
        switch settled {
        case .pageChanged:
            // An element of the old page is gone with it, and that proves nothing.
            if expect?.within != nil { return .unverified(Observation("the page navigated; the element named by 'within' is gone")) }
            return .verified(Observation("the \(name) reached its target and the page navigated"))
        case .silent:
            return .unverified(Observation("the \(name) was sent, but the page navigated, closed or did not answer before it could be checked"))
        case .answer(let report):
            switch report["by"]?.string {
            case "expect": return .verified(Observation("the expected condition holds now and did not before"))
            case "element": return .verified(Observation("the \(name) reached its target and the state of the element changed"))
            case "dropTarget": return .verified(Observation("a trusted drop arrived and the element at the drop point changed"))
            case "focus": return .verified(Observation("the key reached the page and the focus or the text cursor moved"))
            case "page": return .verified(Observation("the \(name) reached its target and the page changed"))
            case "gone": return .unverified(Observation("the element named by 'within' is gone after the \(name)"))
            default: return .unverified(Observation(Self.missing(name, report)))
            }
        }
    }

    /// Says what was seen without the text of the condition or of the page.
    private static func missing(_ name: String, _ report: JSONValue) -> String {
        let delivery = if report["arrived"]?.bool == true {
            "the \(name) reached its target, but no change was seen"
        } else if report["elsewhere"]?.bool == true {
            "the \(name) reached another element than its target"
        } else {
            "the page reported no \(name)"
        }
        switch report["condition"]?.string {
        case "holds": return delivery + "; the expected condition held already before"
        case "fails": return delivery + "; the expected condition does not hold"
        case "secure": return delivery + "; a secure field cannot be checked"
        case "unknown": return delivery + "; the page could not be read completely"
        default: return delivery
        }
    }
}
