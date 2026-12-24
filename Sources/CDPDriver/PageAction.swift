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
        try await arm(aim.token, "click", expect, document, permit)
        try await mouse("mouseMoved", aim.x, aim.y, holding: .nothing, permit)
        let last = try await confirm(aim, document, permit)
        try await mouse("mousePressed", aim.x, aim.y, holding: .button, permit)
        try await mouse("mouseReleased", aim.x, aim.y, holding: .nothing, permit)
        return try await proof(of: "click", expect, before: last.condition, document, permit)
    }

    private func hover(
        _ target: Target, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        let aim = try await reachable(target, document, permit)
        try await arm(aim.token, "mousemove", nil, document, permit)
        try await confirm(aim, document, permit)
        try await mouse("mouseMoved", aim.x, aim.y, holding: .nothing, permit)
        return try await proof(of: "pointer", nil, before: nil, document, permit)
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
        try await checkSurroundings(of: token, isTyping: true, document, permit)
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
        let token = try await focused(document, permit)
        try await arm(nil, "keydown", expect, document, permit)
        try await checkBinding(document, permit)
        let last = try await read("confirm", [.null], document, permit)
        try await checkSurroundings(of: token, isTyping: false, document, permit)
        guard try await focused(document, permit) == token else { throw refused(.staleElement) }
        // Asked last: the page can move the focus to a button or into a password field at any time.
        let focus = try await read(
            "focusProblem", [token.map { .string($0) } ?? .null, .bool(!stroke.entersText)], document, permit
        )
        switch focus["problem"]?.string {
        case nil: break
        case "moved": throw refused(.staleElement)
        default: throw refused(.unsupported)
        }
        try await event("Input.dispatchKeyEvent", stroke.down, holding: .key(stroke.up), permit)
        try await event("Input.dispatchKeyEvent", stroke.up, holding: .nothing, permit)
        return try await proof(of: "key", expect, before: last["condition"]?.string, document, permit)
    }

    private func scroll(
        _ target: Target, _ dx: Double, _ dy: Double, _ document: PageDocument, _ permit: borrowing ActionPermit
    ) async throws(ActionError) -> Proof {
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { throw .notDispatched(.unsupported) }
        let aim = try await reachable(target, for: .wheel, document, permit)
        guard let layout = try await layout(document, permit) else { throw refused(.unsupported) }
        _ = try await read("armScroll", [.number(aim.x), .number(aim.y)], document, permit)
        try await confirm(aim, for: .wheel, document, permit)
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
        _ = try await reachable(to, for: .drop, document, permit)
        let start = try await reachable(from, document, permit)
        // Bringing one end into view can move the other one out of it.
        let end = try await aim(at: to, for: .drop, document, permit)
        guard let end, start.isDraggable else { throw refused(.unsupported) }
        let origin = try await ownFrame(start, permit), goal = try await ownFrame(end, permit)
        let hold = HeldInput.Hold.drag(from: origin)

        try await arm(end.token, "drop", expect, document, permit)
        let interception = try held.prepare("Input.setInterceptDrags", ["enabled": true], holding: .interception, by: gesture)
        try await answered(interception, permit)
        let drags = page.connection.nextDrag(in: page.session)
        try await mouse("mouseMoved", start.x, start.y, holding: .interception, permit)
        try await confirm(start, document, permit)
        try await mouse("mousePressed", start.x, start.y, holding: hold, permit)
        // Two moves: the first passes the distance at which the browser takes it for a drag.
        let length = max(hypot(end.x - start.x, end.y - start.y), 1)
        for step in [10.0, 20.0] {
            let part = min(step / length, 1)
            try await mouse(
                "mouseMoved", start.x + (end.x - start.x) * part, start.y + (end.y - start.y) * part,
                isPressed: true, holding: hold, permit
            )
        }
        guard let data = await page.connection.first(of: drags, in: page.session, until: limit(permit)).flatMap(Self.withoutFiles) else {
            throw .dispatchedUnverified(Observation("the button was pressed and moved, but the page started no drag"))
        }
        try await confirm(end, for: .drop, document, permit)
        try await dragEvent("dragEnter", end, data, holding: hold, permit)
        try await dragEvent("dragOver", end, data, holding: hold, permit)
        let last = try await confirm(end, for: .drop, document, permit)
        try await dragEvent("drop", end, data, holding: hold, permit)
        try await mouse("mouseReleased", end.x, end.y, holding: origin == goal ? .interception : hold, permit)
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
        _ type: String, _ aim: Aim, _ data: JSONValue, holding hold: HeldInput.Hold, _ permit: borrowing ActionPermit
    ) async throws(ActionError) {
        try await event(
            "Input.dispatchDragEvent", ["type": .string(type), "x": .number(aim.x), "y": .number(aim.y), "data": data],
            holding: hold, permit
        )
    }
}
