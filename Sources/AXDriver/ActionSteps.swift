import CoreGraphics
import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit

extension AccessibilityDriver {
    /// Reads everything that decides whether and how to act, and what the window looks like before.
    func prepare(
        _ operation: Operation, on target: Referenced, in window: WindowRef, expect: Condition?
    ) throws -> Ready? {
        let root = try locate(window)
        let content = try check(target, root: root)
        let human = try requireHumanElsewhere(root, pid: window.pid)
        guard content.isEnabled, !content.isSecure else { throw Problem.unsupported }

        let changes = Changes()
        func ready(_ act: Act, on element: AXElement, _ before: Before) -> Ready {
            Ready(act: act, element: element, target: target, pid: window.pid, before: before, changes: changes)
        }
        switch operation {
        case .click:
            guard !MenuReference.opensMenu(content) else { throw Problem.unsupported }
            if ["AXMenuItem", "AXMenuBarItem"].contains(content.role), human.focused != root { throw Problem.unsupported }
            let (act, element) = try clickAct(target, content)
            subscribe(changes, pid: window.pid)
            let judged = try expect.map { try judge($0, in: window, root: root) }
            let (tree, state) = (try readTree(root), try calls.describe(element).content)
            // Read twice: what changes by itself proves nothing later.
            let (treeAgain, stateAgain) = (try readTree(root), try calls.describe(element).content)
            let isSteady = tree.end != .time && treeAgain.end != .time && tree.contents == treeAgain.contents
            return ready(act, on: element, .look(
                window: isSteady ? tree.contents : nil, element: state == stateAgain ? state : nil, expectFailed: judged == .fails))

        case .insert(let text):
            _ = try insertion(of: text, into: target.element, content: content)
            subscribe(changes, pid: window.pid)
            return ready(.insert(text), on: target.element, .none)

        case .scroll(let link, let points):
            for element in target.path.reversed() {
                guard let bar = try calls.element(link, of: element) else { continue }
                guard let position = try calls.value(of: bar)?.number, try calls.canSet(.value, of: bar),
                      let hidden = try hiddenLength(of: element, link), hidden > 0
                else { throw Problem.unsupported }
                guard Self.scrolled(position, by: points / hidden) != position else { return nil }
                subscribe(changes, pid: window.pid)
                return ready(.scroll(by: points / hidden), on: bar, .position(position))
            }
            throw Problem.unsupported
        }
    }

    /// An app that reports no changes is still operated; its effect is then looked for at the end.
    private func subscribe(_ changes: Changes, pid: Int32) {
        try? changes.subscribe { try calls.observeChanges(pid: pid, $0) }
    }

    /// Checks once more what may have changed since `prepare`, then acts. It throws only while
    /// nothing was done; what the app answers to the action itself is part of the result.
    func carryOut(_ ready: Ready, as step: Step) throws -> Acted {
        let before = try requireHumanElsewhere(ready.target.window, pid: ready.pid)
        let content = try check(ready.target, root: ready.target.window)
        guard content.isEnabled else { throw Problem.unsupported }

        let effect: Effect
        let run: () throws(AXCallFailure) -> Void
        let element = ready.element
        let calls = self.calls
        switch ready.act {
        case .press:
            effect = .look(ready.before)
            run = { () throws(AXCallFailure) in try calls.press(element) }
        case .select:
            effect = .look(ready.before)
            run = { () throws(AXCallFailure) in try calls.set(.selected, to: .number(1), of: element) }
        case .insert(let text):
            let insertion = try insertion(of: text, into: element, content: content)
            effect = .text(insertion.expected, isNew: !insertion.expected.isSameText(as: insertion.before))
            let (attribute, sent) = insertion.atCaret ? (AXSettable.selectedText, text) : (.value, insertion.expected)
            run = { () throws(AXCallFailure) in try calls.set(attribute, to: .text(sent), of: element) }
        case .scroll(let fraction):
            guard let position = try calls.value(of: element)?.number else { throw Problem.stale }
            let isSteady = ready.before == .position(position)
            effect = .position(from: position, forward: fraction > 0, isSteady: isSteady)
            let goal = Self.scrolled(position, by: fraction)
            run = { () throws(AXCallFailure) in try calls.set(.value, to: .number(goal), of: element) }
        }

        guard step.beginActing() else { throw Problem.cancelled }
        var failure: AXCallFailure?
        do { try run() } catch { failure = error }
        return Acted(
            element: element, root: ready.target.window, effect: effect, failure: failure,
            disturbances: (try? humanState(pid: ready.pid)).map { $0.disturbances(since: before) }, changes: ready.changes
        )
    }

    /// Presses the target, or selects it or the row it is in when it cannot be pressed.
    private func clickAct(_ target: Referenced, _ content: NodeContent) throws -> (Act, AXElement) {
        if try calls.canPress(target.element) { return (.press, target.element) }
        if try calls.canSet(.selected, of: target.element) { return (.select, target.element) }
        guard ["AXCell", "AXStaticText", "AXImage"].contains(content.role) else { throw Problem.unsupported }
        for element in target.path.reversed() where try calls.attributes(of: element).role == "AXRow" {
            guard try calls.canSet(.selected, of: element) else { break }
            return (.select, element)
        }
        throw Problem.unsupported
    }

    private struct Insertion {
        let before: String
        let expected: String
        let atCaret: Bool
    }

    /// At the caret, or in place of the selection. A field without a caret gets the text at its end.
    private func insertion(of text: String, into element: AXElement, content: NodeContent) throws -> Insertion {
        let before: String
        switch content.value {
        case .text(let value): before = value
        case nil where Self.textRoles.contains(content.role): before = ""
        default: throw Problem.unsupported
        }
        let selection = try calls.selection(of: element)
        let atCaret = try selection != nil && calls.canSet(.selectedText, of: element)
        guard try atCaret || calls.canSet(.value, of: element) else { throw Problem.unsupported }
        let length = (before as NSString).length
        let range = selection ?? NSRange(location: length, length: 0)
        guard range.location <= length, range.length <= length - range.location else { throw Problem.unsupported }
        let expected = (before as NSString).replacingCharacters(in: range, with: text)
        return Insertion(before: before, expected: expected, atCaret: atCaret)
    }

    /// How much of the content of a scroll area is outside of it.
    private func hiddenLength(of area: AXElement, _ link: AXLink) throws -> Double? {
        func length(_ frame: CGRect) -> CGFloat { link == .verticalScrollBar ? frame.height : frame.width }
        guard let visible = try calls.attributes(of: area).frame.map(length) else { return nil }
        let parts = try calls.children(of: area, limit: limits.childrenPerElement).elements
        let lengths = try parts.compactMap { try calls.attributesUnlessGone(of: $0)?.frame.map(length) }
        return lengths.max().map { Double($0 - visible) }
    }

    private static func scrolled(_ position: Double, by fraction: Double) -> Double { min(max(position + fraction, 0), 1) }
}

enum Act: Sendable {
    case press, select
    case insert(String)
    /// A share of the part of the content that is out of sight.
    case scroll(by: Double)
}

/// What was seen before the action. A part is nil when it changed by itself.
enum Before: Hashable, Sendable {
    case none
    case look(window: [NodeContent]?, element: NodeContent?, expectFailed: Bool)
    case position(Double)
}

struct Ready: Sendable {
    let act: Act
    let element: AXElement
    let target: Referenced
    let pid: Int32
    let before: Before
    let changes: Changes
}

enum Effect: Sendable {
    case look(Before)
    case text(String, isNew: Bool)
    case position(from: Double, forward: Bool, isSteady: Bool)
}

/// A step that may have taken effect, whatever the app answered.
struct Acted: Sendable {
    let element: AXElement
    let root: AXElement
    let effect: Effect
    let failure: AXCallFailure?
    /// Read right after the action, so that later moves of the human are not counted. Nil when the
    /// app did not say.
    let disturbances: Set<Disturbance>?
    let changes: Changes
}

extension AXContent {
    var number: Double? {
        guard case .number(let number) = self else { return nil }
        return number
    }
}
