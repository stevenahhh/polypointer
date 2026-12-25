import CoreGraphics
import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit

extension AccessibilityDriver {
    /// The look that every step takes twice: before its authorization, so that most changes end it
    /// without an event, and again directly before its call. First it reads what the action needs and
    /// what its effect is compared with, which can take seconds. Then it finds the window and the path
    /// to the element again, reads everything that tells its item once more, the element last, and asks
    /// where the person is and which window has the commands of the app.
    ///
    /// Accessibility offers no way to check and act at once. Not seen is what changes after its own
    /// last read: the person only between the last answer of the app and the arrival of the call, the
    /// element also during the few reads about the person, and a text of its item also during the reads
    /// of the rest of the item. Nil when there is nothing to do.
    ///
    /// Before an event the texts around the target come last of all, after the person.
    ///
    /// With `mustBeUnchanged` both looks also compare the texts of the `Section` of the target with those of the
    /// last rating, and without a rating nothing begins.
    func look(
        _ operation: Operation, on target: Referenced, in window: WindowRef, expect: Condition?, mustBeUnchanged: Bool, after first: LookBefore? = nil
    ) throws -> LookBefore? {
        do {
            trail?.reach(.readTarget)
            let gathered = Result { try facts(operation, target, expect, in: window, mustBeUnchanged, after: first?.basis) }
            if case .failure(let failure as AXCallFailure) = gathered, failure != .invalidElement { throw failure }
            trail?.reach(.findWindowAgain)
            let root = try locate(window)
            if let told = target.told, told.isInWebContent != isInWebContent(target) { throw Problem.stale }
            try requireOutsideOfTabBar(target)
            // Before the last read of the element, so that nothing is asked between that and the person.
            var needsCommands = false
            if case .press? = (try? gathered.get())?.act { needsCommands = maySendCommand(target) }
            if case .clickByEvent = operation { needsCommands = clickMaySendCommand(target) }
            if !operation.isByEvent, let section = first?.basis.section { try checkSection(section, of: target) }
            trail?.reach(.checkTarget)
            // An element that is another one by now is stale, whatever else was wrong with it.
            let content = try check(target, root: root, evidence: (try? gathered.get())?.basis.evidence ?? [], mustBeUnchanged: mustBeUnchanged)
            let facts: Facts?
            do {
                facts = try gathered.get()
            } catch {
                trail?.reach(.firstLookFailed, part: trail?.steps.last { $0.check == .checkItem }?.part)
                throw error
            }
            guard let facts else { return nil }
            guard content.isEnabled, !content.isSecure else { throw Problem.unsupported }
            let seen = try facts.seen(content)
            var needsMain = false
            let human: HumanState
            trail?.reach(.askPerson)
            do {
                human = try requireHumanElsewhere(root, pid: window.pid, needsCommands: needsCommands)
            } catch Problem.commandGoesElsewhere where makesWindowMain && first == nil && !operation.isByEvent {
                human = try requireHumanElsewhere(root, pid: window.pid, needsCommands: false)
                guard !human.mayBeInFront else { throw Problem.commandGoesElsewhere }
                needsMain = true
            }
            // An event waits for a ticket that asks for fresh texts and looks at the person once more. So nothing is asked
            // of the app after them.
            if operation.isByEvent, let section = first?.basis.section {
                trail?.reach(.compareTexts)
                try checkSection(section, of: target)
            }
            return LookBefore(
                act: facts.act, element: facts.element, basis: facts.basis, seen: seen, human: human, needsMain: needsMain, textsReadAt: clock.now)
        } catch let failure as AXCallFailure where failure == .invalidElement {
            throw Problem.stale
        }
    }

    private struct Facts {
        let act: Act
        let element: AXElement
        let basis: LookBefore.Basis
        /// The state before the action, given what the target is at its last check.
        let seen: (NodeContent) throws -> LookBefore.Seen
    }

    /// Only the first look reads the whole window. The last one, with a `basis`, reads again what the first
    /// one found to matter: all that tells the item, and all that an effect is looked for in. Of the rest of
    /// the window it does not see that another item has become equal to this one meanwhile.
    private func facts(
        _ operation: Operation, _ target: Referenced, _ expect: Condition?, in window: WindowRef, _ mustBeUnchanged: Bool,
        after earlier: LookBefore.Basis?
    ) throws -> Facts? {
        switch operation {
        case .click, .clickByEvent:
            let isWholeAsked = expect.map { $0.within == nil } ?? false
            let tree = earlier == nil || isWholeAsked ? try readTree(target.window) : nil
            let basis = try earlier ?? basis(of: target, in: tree!, mustBeUnchanged)
            let content = try calls.describe(target.element).content
            guard !MenuReference.opensMenu(content) else { throw Problem.unsupported }
            let (act, element) = operation.isByEvent ? (.event, target.element) : try clickAct(target, content)
            let other = element == target.element ? nil : try calls.describe(element).content
            let judged = try expect.map { isWholeAsked ? $0.judge(tree!) : try judge($0, in: window, root: target.window) }
            let around = try basis.vicinity.flatMap { try read($0) }
            // Not knowing the windows of the app only leaves out one kind of proof.
            let opened = try? openings(of: window, root: target.window)
            return Facts(act: act, element: element, basis: basis) { content in
                // Unlike typing, a click has no reason to find another value in a field.
                guard !Self.textRoles.contains(content.role) || content.value == target.content.value else { throw Problem.stale }
                let state = other ?? content
                let shown = [tree?.nodes, around?.nodes].compactMap { $0?.first { $0.element == element }?.content }
                guard shown.allSatisfy({ $0 == state }) else {
                    // The window changed during this look, so what was read is not its state before the action.
                    return .click(element: state, vicinity: nil, openings: opened, judged: judged.map { _ in .unknown })
                }
                return .click(element: state, vicinity: around?.contents, openings: opened, judged: judged)
            }

        case .insert(let text):
            let basis = try earlier ?? basis(of: target, in: readTree(target.window), mustBeUnchanged)
            let content = try calls.describe(target.element).content
            let insertion = try insertion(of: text, into: target.element, content: content)
            let act = insertion.atCaret ? Act.set(.selectedText, .text(text)) : .set(.value, .text(insertion.expected))
            return Facts(act: act, element: target.element, basis: basis) { now in
                guard now.value == content.value else { throw Problem.stale }
                return .text(insertion)
            }

        case .scroll(let link, let points):
            // Scrolling moves the rows of a list and does no harm to them, so it is asked only when it must be.
            let basis = try mustBeUnchanged
                ? earlier ?? basis(of: target, in: readTree(target.window), true) : LookBefore.Basis(evidence: [], vicinity: nil)
            for element in target.path.reversed() {
                guard let bar = try calls.element(link, of: element) else { continue }
                guard let position = try calls.value(of: bar)?.number, try calls.canSet(.value, of: bar),
                      let hidden = try hiddenLength(of: element, link), hidden > 0
                else { throw Problem.unsupported }
                let goal = min(max(position + points / hidden, 0), 1)
                guard goal != position else { return nil }
                return Facts(act: .set(.value, .number(goal)), element: bar, basis: basis) { _ in
                    .position(position, forward: goal > position)
                }
            }
            throw Problem.unsupported

        case .scrollByEvent:
            let basis = try earlier ?? basis(of: target, in: readTree(target.window), mustBeUnchanged)
            for element in target.path.reversed() {
                guard let bar = try calls.element(.verticalScrollBar, of: element), let position = try calls.value(of: bar)?.number else { continue }
                return Facts(act: .event, element: bar, basis: basis) { _ in .position(position, forward: true) }
            }
            return Facts(act: .event, element: target.element, basis: basis) { _ in .unreadable }
        }
    }

    private func basis(of target: Referenced, in tree: WindowTree, _ mustBeUnchanged: Bool) throws -> LookBefore.Basis {
        let (outline, index, section, shown) = try checkItem(target, in: tree, mustBeUnchanged: mustBeUnchanged)
        return LookBefore.Basis(
            evidence: outline.evidence(of: index, withTold: target.told != nil, shown: shown), vicinity: outline.vicinity(of: index), section: section)
    }

    /// What is around an element now, as far as it can prove an action. Something that is gone has no content.
    /// Nil when not all of it was read, or when it is not known whether it is gone.
    func read(_ vicinity: Vicinity) throws(AXCallFailure) -> (nodes: [Node], contents: [NodeContent])? {
        do {
            let (siblings, isAll) = try calls.children(of: vicinity.parent, limit: limits.childrenPerElement)
            guard siblings.contains(vicinity.member) else { return isAll ? ([], []) : nil }
        } catch {
            guard error == .invalidElement else { throw error }
            return nil
        }
        do {
            let tree = try readTree(vicinity.member)
            return tree.end == .complete ? (tree.nodes, tree.readingOrder.map { tree.nodes[$0].content.asProof() }) : nil
        } catch {
            guard error == .invalidElement else { throw error }
            return ([], [])
        }
    }

    /// The windows of the app, and the sheets, popovers and menus directly in the leased one. Those deeper
    /// in it count only in the vicinity of the target. Of the windows only the number counts, because the
    /// app names another one when a tab is switched. Nil when not all of them are known.
    func openings(of window: WindowRef, root: AXElement) throws(AXCallFailure) -> Openings? {
        let (parts, isAll) = try calls.children(of: root, limit: limits.childrenPerElement)
        guard isAll, let windows = try? calls.windows(pid: window.pid) else { return nil }
        var found: Set<AXElement> = []
        for part in parts {
            guard let attributes = try? calls.attributes(of: part) else { return nil }
            if ["AXSheet", "AXDrawer", "AXPopover", "AXMenu"].contains(attributes.role) { found.insert(part) }
        }
        return Openings(windows: windows.count, parts: found)
    }

    /// Looks again and acts. It throws only while nothing was done; what the app answers to the action
    /// itself is part of the result.
    func carryOut(
        _ operation: Operation, on target: Referenced, in window: WindowRef, expect: Condition?, mustBeUnchanged: Bool,
        after first: LookBefore, as step: Step, unless stop: StopCheck, changes: Changes
    ) throws -> Acted {
        if first.needsMain {
            guard step.beginActing() else { throw Problem.cancelled }
            guard try locate(window) == target.window else { throw Problem.stale }
            try makeMain(target.window, pid: window.pid, unless: stop)
        }
        let last: LookBefore?
        do {
            last = try look(operation, on: target, in: window, expect: expect, mustBeUnchanged: mustBeUnchanged, after: first)
        } catch Problem.changing {
            // Asking again would need another authorization.
            throw Problem.stale
        }
        guard let last else { throw Problem.stale }
        if case (.text(let before), .text(let now)) = (first.seen, last.seen), before.before != now.before { throw Problem.stale }
        guard first.needsMain || step.beginActing() else { throw Problem.cancelled }
        var failure: AXCallFailure?
        // The looks can take seconds, and an engine that is stuck drops no step. Nothing may come between this
        // and the call.
        guard !stop.isStopped else { throw Problem.cancelled }
        do {
            switch last.act {
            case .press: try calls.press(last.element)
            case .set(let attribute, let content): try calls.set(attribute, to: content, of: last.element)
            case .event: preconditionFailure("another driver posts the event")
            }
        } catch {
            failure = error
        }
        return Acted(
            element: last.element, vicinity: last.basis.vicinity, root: target.window, effect: last.seen.effect(after: first.seen), failure: failure,
            disturbances: (try? humanState(pid: window.pid)).map { $0.disturbances(since: last.human) }, changes: changes
        )
    }

    /// Presses the target, or selects it or the row it is in when it cannot be pressed.
    private func clickAct(_ target: Referenced, _ content: NodeContent) throws -> (Act, AXElement) {
        if try calls.canPress(target.element) { return (.press, target.element) }
        if try calls.canSet(.selected, of: target.element) { return (.set(.selected, .number(1)), target.element) }
        guard ["AXCell", "AXStaticText", "AXImage"].contains(content.role) else { throw Problem.unsupported }
        for element in target.path.reversed() where try calls.attributes(of: element).role == "AXRow" {
            guard try calls.canSet(.selected, of: element) else { break }
            return (.set(.selected, .number(1)), element)
        }
        throw Problem.unsupported
    }

    struct Insertion: Sendable {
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

}

enum Act: Sendable {
    case press
    case set(AXSettable, AXContent)
    /// Not done through accessibility.
    case event
}

struct Openings: Hashable, Sendable {
    let windows: Int
    let parts: Set<AXElement>
}

/// The state right before an action.
struct LookBefore: Sendable {
    enum Seen: Sendable {
        /// A part is nil when it was not read well enough to be compared.
        case click(element: NodeContent, vicinity: [NodeContent]?, openings: Openings?, judged: Judgement?)
        case text(AccessibilityDriver.Insertion)
        case position(Double, forward: Bool)
        /// Nothing can show the effect.
        case unreadable
    }

    /// What the last look reads again.
    struct Basis: Sendable {
        let evidence: [Reading]
        let vicinity: Vicinity?
        /// Whose texts must be the ones of the rating.
        var section: Section?
    }

    let act: Act
    let element: AXElement
    let basis: Basis
    let seen: Seen
    let human: AccessibilityDriver.HumanState
    /// The window has to become the main one of its app before the press.
    let needsMain: Bool
    /// Directly after the last look had compared the texts. The rest of a look can take long in a slow app.
    let textsReadAt: Moment

    /// What this look did, and not what it was asked to do: there is a section only when its texts were compared.
    var texts: TextsLook { basis.section == nil ? .notCompared : .compared }
}

extension LookBefore.Seen {
    /// What the action has to change. What differs between the two looks changes by itself and proves
    /// nothing, and neither does what the last look showed already.
    func effect(after first: Self) -> Effect {
        switch (first, self) {
        case (
            .click(let firstElement, let firstVicinity, let firstOpenings, let firstJudged),
            .click(let element, let vicinity, let openings, let judged)
        ):
            .change(
                element: firstElement == element ? element : nil, vicinity: firstVicinity == vicinity ? vicinity : nil,
                openings: firstOpenings == openings ? openings : nil, expectFailed: firstJudged == .fails && judged == .fails)
        case (_, .text(let insertion)):
            .text(insertion.expected, isNew: !insertion.expected.isSameText(as: insertion.before))
        case (.position(let earlier, _), .position(let position, let forward)):
            .position(from: position, forward: forward, isSteady: earlier == position)
        case (_, .unreadable): .unreadable
        case (_, .click), (_, .position):
            preconditionFailure("both looks are taken for the same operation")
        }
    }
}

enum Effect: Sendable {
    /// A part is nil when it changed by itself.
    case change(element: NodeContent?, vicinity: [NodeContent]?, openings: Openings?, expectFailed: Bool)
    case text(String, isNew: Bool)
    case position(from: Double, forward: Bool, isSteady: Bool)
    case unreadable
}

/// A step that may have taken effect, whatever the app answered.
struct Acted: Sendable {
    let element: AXElement
    let vicinity: Vicinity?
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
