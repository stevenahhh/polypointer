import CoreGraphics
import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit

/// One check of the looks before an action that would refuse it, found while going on past the ones before.
@_spi(ContentCase) public struct DryFinding: Sendable {
    public struct Unread: Sendable {
        public let part: String
        /// The roles from the window down to the element.
        public let path: String
        public let element: AXElement

        public init(part: String, path: String, element: AXElement) { (self.part, self.path, self.element) = (part, path, element) }
    }

    /// 1 for the first look, 2 for the last one.
    public let look: Int
    public let check: String
    public let refusal: ActionError
    public let role: String?
    public let part: EventTrail.Part?
    public let unread: [Unread]

    public init(look: Int, check: String, refusal: ActionError, role: String?, part: EventTrail.Part?, unread: [Unread]) {
        (self.look, self.check, self.refusal, self.role, self.part, self.unread) = (look, check, refusal, role, part, unread)
    }
}

extension AccessibilityDriver {
    private struct DryStep: Sendable {
        let look: Int
        let check: String
        let error: any Error
        let role: String?
        let part: EventTrail.Part?
        let unread: [DryFinding.Unread]
    }

    /// Every check of the first and the last look of an action on a reference that would refuse it, in the order of the product,
    /// and nothing is done: no permit, no press, nothing set. The first one is what `perform` answers. The last look is taken only when the
    /// first one refuses nothing. Only ProbeDriver asks for this.
    @_spi(ContentCase) public func dryLook(_ intent: Intent, in window: WindowRef, mustBeUnchanged: Bool = false) async -> [DryFinding] {
        guard let request = Request(intent), let operation = request.operations.first else {
            return [DryFinding(look: 1, check: "intent", refusal: .notDispatched(.unsupported), role: nil, part: nil, unread: [])]
        }
        guard let target = references.find(request.reference, in: window) else {
            return [DryFinding(look: 1, check: "reference", refusal: .notDispatched(.staleElement), role: nil, part: nil, unread: [])]
        }
        let steps: [DryStep]
        do {
            steps = try await whileChanging(until: clock.now + Self.readTimeout) { deadline in
                try await lanes.withTurn(for: window.pid, until: deadline) { turn in
                    try await turn.call(until: deadline) { [self] in
                        dry(operation, target, window, request.expect, mustBeUnchanged)
                    }
                }
            }
        } catch {
            steps = [DryStep(look: 1, check: "readTarget", error: error, role: nil, part: nil, unread: [])]
        }
        var found: [DryFinding] = []
        for step in steps {
            found.append(DryFinding(
                look: step.look, check: step.check, refusal: await actionError(step.error, in: window, afterEarlierStep: false),
                role: step.role, part: step.part, unread: step.unread))
        }
        return found
    }

    private func dry(
        _ operation: Operation, _ target: Referenced, _ window: WindowRef, _ expect: Condition?, _ mustBeUnchanged: Bool
    ) -> [DryStep] {
        var steps: [DryStep] = []
        let basis = dryLook(1, operation, target, window, expect, mustBeUnchanged, after: nil, into: &steps)
        if steps.isEmpty, let basis { _ = dryLook(2, operation, target, window, expect, mustBeUnchanged, after: basis, into: &steps) }
        return steps
    }

    /// The checks of `look(_:on:in:expect:mustBeUnchanged:after:)`, one by one. It uses the same functions, and `DryLookTests`
    /// holds that the first refusal here is the one of the product.
    private func dryLook(
        _ number: Int, _ operation: Operation, _ target: Referenced, _ window: WindowRef, _ expect: Condition?, _ mustBeUnchanged: Bool,
        after earlier: LookBefore.Basis?, into steps: inout [DryStep]
    ) -> LookBefore.Basis? {
        let began = trail?.steps.count ?? 0
        func newPart() -> EventTrail.Part? { trail?.steps.dropFirst(began).last { $0.part != nil }?.part }
        // What the first look found is thrown by the product only after the last look of the element, so it comes behind it here too.
        var later: [DryStep] = []
        func refuse(
            _ check: String, _ error: any Error, role: String? = nil, part: EventTrail.Part? = nil, unread: [DryFinding.Unread] = [],
            isDeferred: Bool = false
        ) {
            let step = DryStep(look: number, check: check, error: error, role: role ?? target.content.role, part: part, unread: unread)
            if isDeferred { later.append(step) } else { steps.append(step) }
        }

        var gathered: Facts?, gatheredError: (any Error)?
        do { gathered = try facts(operation, target, expect, in: window, mustBeUnchanged, after: earlier) } catch { gatheredError = error }
        var isExplained = false
        func explain(_ error: any Error) { if let own = error as? Problem, let all = gatheredError as? Problem, own == all { isExplained = true } }

        // What the first look reads, each part by itself, so that a refusal behind another one shows too.
        var act: Act?
        if earlier == nil, let tree = try? readTree(target.window) {
            let outline = TreeOutline(tree)
            if let index = outline.index(of: target.element) {
                let before = trail?.steps.count ?? 0
                do {
                    _ = try checkItem(target, in: tree, mustBeUnchanged: mustBeUnchanged)
                } catch {
                    explain(error)
                    let unread = outline.unreadParts(of: index).map {
                        DryFinding.Unread(part: $0.part.rawValue, path: outline.rolePath(to: $0.index), element: tree.nodes[$0.index].element)
                    }
                    refuse("checkItem", error, part: trail?.steps.dropFirst(before).last { $0.part != nil }?.part, unread: unread, isDeferred: true)
                }
            } else {
                refuse("checkItem", Problem.stale, isDeferred: true)
            }
        }
        if let content = try? calls.describe(target.element).content {
            switch operation {
            case .click, .clickByEvent:
                if MenuReference.opensMenu(content) {
                    refuse("readTarget", Problem.unsupported, isDeferred: true)
                    explain(Problem.unsupported)
                } else {
                    do { act = try clickAct(target, content).0 } catch { refuse("readTarget", error, isDeferred: true); explain(error) }
                }
            case .insert(let text):
                do { _ = try insertion(of: text, into: target.element, content: content) } catch { refuse("readTarget", error, isDeferred: true); explain(error) }
            default: break
            }
        }
        if let gatheredError, !isExplained { refuse("readTarget", gatheredError, part: newPart(), isDeferred: true) }

        // What the last look reads again.
        var root = target.window
        do { root = try locate(window) } catch { refuse("findWindowAgain", error) }
        if let told = target.told, told.isInWebContent != isInWebContent(target) { refuse("findWindowAgain", Problem.stale) }
        do { try requireOutsideOfTabBar(target) } catch { refuse("outsideOfTabBar", error) }
        var needsCommands = false
        if case .press? = gathered?.act { needsCommands = maySendCommand(target) }
        if let section = earlier?.section, !operation.isByEvent {
            do { try checkSection(section, of: target) } catch { refuse("checkSection", error) }
        }
        do { try checkPath(target, root: root) } catch { refuse("checkPath", error) }
        do {
            try checkEvidence(gathered?.basis.evidence ?? [], of: target)
        } catch {
            refuse("checkEvidence", error is Problem && mustBeUnchanged ? Problem.textsChanged : error, part: newPart())
        }
        do {
            let content = try unlessGone { () throws(AXCallFailure) in try calls.describe(target.element).content }
            if let part = Self.mismatch(content, target.content) {
                refuse("checkContent", Problem.stale, part: part)
            } else if !content.isEnabled || content.isSecure {
                refuse("checkContent", Problem.unsupported)
            }
        } catch {
            refuse("checkContent", error)
        }
        steps += later
        do { _ = try requireHumanElsewhere(root, pid: window.pid, needsCommands: needsCommands) } catch { refuse("askPerson", error) }
        // The product asks whether the app sends commands to this window only when the first look read the target. Once it does, this
        // may refuse next, so it is listed behind the others and never first.
        if gathered == nil, case .press? = act, steps.contains(where: { $0.check != "askPerson" }) {
            do {
                _ = try requireHumanElsewhere(root, pid: window.pid, needsCommands: maySendCommand(target))
            } catch {
                if !steps.contains(where: { $0.check == "askPerson" }) { refuse("askPersonCommands", error) }
            }
        }
        return gathered?.basis
    }
}
