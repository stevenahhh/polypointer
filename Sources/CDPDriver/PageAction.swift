import Foundation
import SeatCore
import SystemKit

/// One action in one page: it finds the target, posts the events and reads back what they did.
/// Whatever it still holds when it ends is released by the caller.
struct PageAction: Sendable {
    static let commandTimeout = Duration.seconds(3)
    /// How long the page gets to react when nothing tells what to expect.
    static let settleTime = Duration.seconds(1)
    static let expectTime = Duration.seconds(3)
    private static let maxTextBytes = 1 << 20

    let driver: BrowserDriver
    let page: PageSession
    let gesture: HeldInput.Gesture
    let window: WindowRef
    /// What a classifier was told about the targets. An approval holds for that and nothing else.
    let judged: [Target?: BrowserDriver.Judged]

    var clock: any EngineClock { driver.host.clock }
    var held: HeldInput { driver.host.held }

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
        if try await read("isField", [.string(aim.token)], document, permit).bool == true {
            return try await focus(aim, expect, document, permit)
        }
        try await arm(aim.token, "click", expect, document, permit)
        let texts = try await lookAtTexts(of: aim.judged, document, permit)
        try await mouse("mouseMoved", aim.x, aim.y, holding: .nothing, texts, permit)
        let last = try await confirm(aim, document, permit)
        try await mouse("mousePressed", aim.x, aim.y, holding: .button, last.texts, permit)
        // What is still held when an action ends is let go outside of the page.
        guard try await holds(aim, document, permit) else { throw .dispatchedUnverified(BrowserDriver.releasedOutside) }
        try await mouse("mouseReleased", aim.x, aim.y, holding: .nothing, last.texts, permit)
        return try await proof(of: "click", expect, before: last.condition, document, permit)
    }

    /// The look between press and release. A closed shadow root can come around the target until then, and only
    /// the browser can tell.
    private func holds(_ aim: Aim, _ document: PageDocument, _ permit: borrowing ActionPermit) async throws(ActionError) -> Bool {
        guard try await read("holds", [.string(aim.token), .number(aim.x), .number(aim.y)], document, permit).bool == true else { return false }
        do {
            let hosts = try await page.read("hosts", [.string(aim.judged)], in: document, until: limit(permit))
            return try await page.hasClosedRoot(hosts, in: document, until: limit(permit)) == (aim.doubt == .otherParts)
        } catch {
            throw failure(error)
        }
    }

    /// A click into a field would only place the caret, so the field gets the focus and no script for clicks runs.
    /// The field before it is left, as with a click, and may save itself then.
    private func focus(
        _ aim: Aim, _ expect: Condition?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        guard let handle = try await handle(of: aim.token, document, permit) else { throw refused(.staleElement) }
        try await arm(aim.token, "focusin", expect, document, permit)
        let last = try await confirm(aim, document, permit)
        try await event("DOM.focus", ["objectId": .string(handle)], holding: .nothing, last.texts, permit)
        // A field can hand the focus on to another one.
        guard try await read("hasFocus", [.string(aim.token)], document, permit).bool == true else {
            return .unverified(Observation("the field got the focus but did not keep it"))
        }
        guard expect == nil else { return try await proof(of: "focus", expect, before: last.condition, document, permit) }
        return .verified(Observation("the field has the focus; no click was sent"))
    }

    private func hover(
        _ target: Target, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        let aim = try await reachable(target, document, permit)
        try await arm(aim.token, "mousemove", nil, document, permit)
        let texts = try await confirm(aim, document, permit).texts
        try await mouse("mouseMoved", aim.x, aim.y, holding: .nothing, texts, permit)
        return try await proof(of: "pointer", nil, before: nil, document, permit)
    }

    private func type(
        _ text: String, _ target: Target?, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        guard page.features.contains(.insertText), !text.isEmpty, text.utf8.count <= Self.maxTextBytes else {
            throw .notDispatched(.unsupported)
        }
        let token: String?, texts: TextsLook
        if let target {
            let aim = try await reachable(target, document, permit)
            guard !aim.isSecure else { throw refused(.unsupported) }
            token = aim.token
            guard let handle = try await handle(of: aim.token, document, permit) else { throw refused(.staleElement) }
            texts = try await lookAtTexts(of: aim.judged, document, permit)
            try await event("DOM.focus", ["objectId": .string(handle)], holding: .nothing, texts, permit)
        } else {
            token = try await focused(document, permit)
            texts = try await lookAtTexts(of: token, document, permit)
        }
        try await checkBinding(document, permit)
        // Many forms show a hint when their field gets the focus, and here it just did.
        if target != nil { _ = try await lookAtTexts(of: token, isAfterFocus: true, document, permit) }
        let prepared = try await read("prepareText", [token.map { .string($0) } ?? .null, .string(text)], document, permit)
        switch prepared["problem"]?.string {
        case nil: break
        case "unfocused" where target != nil, "stale": throw refused(.staleElement)
        default: throw refused(.unsupported)
        }
        try await event("Input.insertText", ["text": .string(text)], holding: .nothing, texts, permit)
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
        let token = try await focused(document, permit)
        // With nothing focused no rating knows a target. Then the page itself has to stay as it is.
        let unfocused = token == nil ? try await read("unfocusedPage", [], document, permit) : .null
        try await arm(nil, "keydown", expect, document, permit)
        try await checkBinding(document, permit)
        // The last look: the page can move the focus to a button or into a password field at any time.
        let last = try await read("confirmFocus", [
            token.map { .string($0) } ?? .null, .bool(!stroke.entersText), known(token).map { .string($0.identity) } ?? .null, unfocused,
        ], document, permit)
        switch last["problem"]?.string {
        case nil where last["same"]?.bool == true: break
        case nil, "stale": throw refused(.staleElement)
        case "changed": throw refused(.surroundingsChanged)
        default: throw refused(.unsupported)
        }
        let texts = unfocused == .null ? try compare(Around(last), of: token) : .compared
        try await event("Input.dispatchKeyEvent", stroke.down, holding: .key(stroke.letGo), texts, permit)
        if stroke.letGo != stroke.up, let token, try await read("holdsKey", [.string(token)], document, permit).bool != true {
            throw .dispatchedUnverified(BrowserDriver.keyLetGo)
        }
        try await event("Input.dispatchKeyEvent", stroke.up, holding: .nothing, texts, permit)
        return try await proof(of: "key", expect, before: last["condition"]?.string, document, permit)
    }

    private func scroll(
        _ target: Target, _ dx: Double, _ dy: Double, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { throw .notDispatched(.unsupported) }
        let aim = try await reachable(target, for: .wheel, document, permit)
        guard let layout = try await layout(document, permit) else { throw refused(.unsupported) }
        _ = try await read("armScroll", [.number(aim.x), .number(aim.y)], document, permit)
        let texts = try await confirm(aim, for: .wheel, document, permit).texts
        try await event("Input.dispatchMouseEvent", [
            "type": "mouseWheel", "x": .number(aim.x), "y": .number(aim.y),
            "deltaX": .number(dx / layout.zoom), "deltaY": .number(dy / layout.zoom),
        ], holding: .nothing, texts, permit)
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
        _ = try await reachable(to, for: .drop, document, permit)
        let start = try await reachable(from, document, permit)
        // Bringing one end into view can move the other one out of it.
        let end = try await aim(at: to, for: .drop, document, permit)
        guard let end, start.isDraggable else { throw refused(.unsupported) }
        let origin = try await ownFrame(start, permit), goal = try await ownFrame(end, permit)
        let hold = HeldInput.Hold.drag(from: origin)

        try await arm(end.token, "drop", expect, document, permit)
        let looks = (try await lookAtTexts(of: start.judged, document, permit), try await lookAtTexts(of: end.judged, document, permit))
        // It holds for every event: a later look that finds a change ends the action.
        let texts: TextsLook = looks == (.compared, .compared) ? .compared : .notCompared
        let interception = try held.prepare("Input.setInterceptDrags", ["enabled": true], holding: .interception, by: gesture)
        try await answered(interception, permit)
        let drags = page.connection.nextDrag(in: page.session)
        try await mouse("mouseMoved", start.x, start.y, holding: .interception, texts, permit)
        try await confirm(start, document, permit)
        try await mouse("mousePressed", start.x, start.y, holding: hold, texts, permit)
        // Two moves: the first passes the distance at which the browser takes it for a drag.
        let length = max(hypot(end.x - start.x, end.y - start.y), 1)
        for step in [10.0, 20.0] {
            let part = min(step / length, 1)
            try await mouse(
                "mouseMoved", start.x + (end.x - start.x) * part, start.y + (end.y - start.y) * part,
                isPressed: true, holding: hold, texts, permit
            )
        }
        guard let data = await page.connection.first(of: drags, in: page.session, until: limit(permit)).flatMap(Self.withoutFiles) else {
            throw .dispatchedUnverified(Observation("the button was pressed and moved, but the page started no drag"))
        }
        try await confirm(end, for: .drop, document, permit)
        try await dragEvent("dragEnter", end, data, holding: hold, texts, permit)
        try await dragEvent("dragOver", end, data, holding: hold, texts, permit)
        let last = try await confirm(end, for: .drop, document, permit)
        try await dragEvent("drop", end, data, holding: hold, texts, permit)
        try await mouse("mouseReleased", end.x, end.y, holding: origin == goal ? .interception : hold, texts, permit)
        // Within one process the drop ends the drag, and a cancel would end it twice. Between two it stays
        // open, and no other drag would begin there.
        if origin != goal { try await answered(try held.endDrag(from: origin, by: gesture), permit) }
        return try await proof(of: "drop", expect, before: last.condition, document, permit)
    }

    /// Chrome lets a page read the files named in a drop. A page has no business naming any.
    private static func withoutFiles(_ data: JSONValue) -> JSONValue? {
        guard case .object(var fields) = data else { return nil }
        fields["files"] = nil
        return .object(fields)
    }

    private func ownFrame(_ aim: Aim, _ permit: borrowing ActionPermit) async throws(ActionError) -> HeldInput.Frame? {
        do {
            return try await page.ownFrame(aim.frame, until: limit(permit))
        } catch {
            throw failure(error)
        }
    }

    private func dragEvent(
        _ type: String, _ aim: Aim, _ data: JSONValue, holding hold: HeldInput.Hold, _ texts: TextsLook,
        _ permit: borrowing ActionPermit
    ) async throws(ActionError) {
        try await event(
            "Input.dispatchDragEvent", ["type": .string(type), "x": .number(aim.x), "y": .number(aim.y), "data": data],
            holding: hold, texts, permit
        )
    }
}
