import CoreGraphics
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit

public enum AXEventKind: Sendable { case click, scroll }

/// The look before another driver posts an event at a place in a window. It has the same rules as the look before a
/// press, and it says where the event goes. It operates nothing.
public struct AXEventLook: Sendable {
    /// The same as long as the control and the texts around it are.
    public let identity: String
    /// From the upper left corner of the window.
    public let point: CGPoint
    /// Whether this look compared the texts around the target with those of the last rating.
    public var texts: TextsLook { last.texts }
    /// When it had compared those texts. When it ended, if it compared none.
    public let textsReadAt: Moment

    fileprivate let driver: AccessibilityDriver
    fileprivate let kind: AXEventKind
    fileprivate let place: Target
    fileprivate let window: WindowRef
    fileprivate let expect: Condition?
    fileprivate let mustBeUnchanged: Bool
    fileprivate let target: Referenced
    fileprivate let changes: Changes
    fileprivate let first: LookBefore
    fileprivate let last: LookBefore

    /// Directly before the event. Throws when the control, its place in the window or the texts around it changed.
    public func again(until deadline: Moment) async throws(ActionError) -> AXEventLook {
        do {
            return try await driver.lanes.withTurn(for: window.pid, until: deadline) { turn in
                try await turn.call(until: deadline) {
                    let (now, point) = try driver.lookForEvent(kind, at: place, on: target, in: window, expect: expect, mustBeUnchanged, after: first)
                    driver.trail?.reach(.comparePlace)
                    guard abs(point.x - self.point.x) < 1, abs(point.y - self.point.y) < 1 else { throw Problem.stale }
                    return AXEventLook(
                        identity: identity, point: self.point, textsReadAt: now.texts == .compared ? now.textsReadAt : driver.clock.now, driver: driver, kind: kind, place: place, window: window, expect: expect,
                        mustBeUnchanged: mustBeUnchanged, target: target, changes: changes, first: first, last: now
                    )
                }
            }
        } catch Problem.changing {
            throw .notDispatched(.staleElement)
        } catch {
            throw await driver.actionError(error, in: window, afterEarlierStep: false)
        }
    }

    /// Looks for what the event did, by the rules for a press.
    public func effect(until deadline: Moment) async -> Proof {
        let acted = Acted(
            element: last.element, vicinity: last.basis.vicinity, root: target.window, effect: last.seen.effect(after: first.seen),
            failure: nil, disturbances: nil, changes: changes
        )
        return await driver.verify(acted, expect: expect, window: window, until: deadline)
    }
}

extension AccessibilityDriver {
    /// With `mustBeUnchanged` every look compares the texts around the target, as before a press after an approval.
    public func look(
        before kind: AXEventKind, at place: Target, in window: WindowRef, expect: Condition?, mustBeUnchanged: Bool, until deadline: Moment
    ) async throws(ActionError) -> AXEventLook {
        let changes = Changes()
        do {
            return try await whileChanging(until: deadline) { deadline in
                try await lanes.withTurn(for: window.pid, until: deadline) { turn in
                    try await turn.call(until: deadline) { [self] in
                        try? changes.subscribe { try calls.observeChanges(pid: window.pid, $0) }
                        trail?.reach(.findWindow)
                        let ref = try reference(for: place, in: window, root: locate(window))
                        trail?.reach(.findTarget)
                        guard let target = references.find(ref, in: window) else { throw Problem.stale }
                        let (first, point) = try lookForEvent(kind, at: place, on: target, in: window, expect: expect, mustBeUnchanged, after: nil)
                        return AXEventLook(
                            identity: ref.token, point: point, textsReadAt: first.texts == .compared ? first.textsReadAt : clock.now, driver: self, kind: kind, place: place, window: window, expect: expect,
                            mustBeUnchanged: mustBeUnchanged, target: target, changes: changes, first: first, last: first
                        )
                    }
                }
            }
        } catch {
            throw await actionError(error, in: window, afterEarlierStep: false)
        }
    }

    fileprivate func lookForEvent(
        _ kind: AXEventKind, at place: Target, on target: Referenced, in window: WindowRef, expect: Condition?, _ mustBeUnchanged: Bool,
        after first: LookBefore?
    ) throws -> (LookBefore, CGPoint) {
        do {
            trail?.reach(.askControls)
            let element = try calls.attributes(of: target.element)
            if kind == .click, Self.menuRoles.contains(element.role) { throw Problem.unsupported }
            guard let around = try calls.attributes(of: target.window).frame, let frame = element.frame else { throw Problem.unsupported }
            let point = switch place {
            case .point(let point): CGPoint(x: around.minX + point.x, y: around.minY + point.y)
            case .element: CGPoint(x: frame.midX, y: frame.midY)
            }
            guard around.contains(point) else { throw Problem.unsupported }
            try requireNoOtherControl(at: point, target, pid: window.pid, isClick: kind == .click)
            // Last, because it ends with the texts.
            guard let look = try look(
                kind == .click ? .clickByEvent : .scrollByEvent, on: target, in: window, expect: expect, mustBeUnchanged: mustBeUnchanged, after: first)
            else { throw Problem.stale }
            return (look, CGPoint(x: point.x - around.minX, y: point.y - around.minY))
        } catch let failure as AXCallFailure where failure == .invalidElement {
            throw Problem.stale
        }
    }

    /// Their menu comes up in front of every app, also of the one the person uses.
    private static let menuRoles: Set<String> = ["AXPopUpButton", "AXMenuButton", "AXComboBox", "AXMenuItem", "AXMenuBarItem"]

    /// An event reaches whatever lies at the point. That has to be the target or a part of it that is no control
    /// itself, and the target must not be a part of another control.
    private func requireNoOtherControl(at point: CGPoint, _ target: Referenced, pid: Int32, isClick: Bool) throws {
        var next = try calls.element(at: point, pid: pid)
        for _ in 0..<limits.depth {
            guard let element = next else { break }
            if element == target.element {
                if isClick { for outer in target.path.dropLast() { try requireNoControl(outer) } }
                return
            }
            if isClick { try requireNoControl(element) }
            next = try calls.element(.parent, of: element)
        }
        throw Problem.otherControl
    }

    /// Not every control that opens a menu has a press action.
    private func requireNoControl(_ element: AXElement) throws {
        if Self.menuRoles.contains(try calls.attributes(of: element).role) { throw Problem.unsupported }
        if try calls.canPress(element) { throw Problem.otherControl }
    }

    /// Whether a click at the target may send a command to another window of its app. A view that is no control sends
    /// none; everything else is judged as before a press.
    func clickMaySendCommand(_ target: Referenced) -> Bool {
        guard let path = try? target.path.map({ try calls.attributes(of: $0) }), let element = path.last,
              Self.plainRoles.contains(element.role) || Self.textRoles.contains(element.role),
              !path.contains(where: { $0.role == "AXToolbar" }), (try? calls.canPress(target.element)) == false
        else { return maySendCommand(target) }
        return false
    }

    private static let plainRoles: Set<String> = ["AXGroup", "AXUnknown", "AXImage", "AXStaticText", "AXRow", "AXCell", "AXLayoutArea", "AXLayoutItem"]
}
