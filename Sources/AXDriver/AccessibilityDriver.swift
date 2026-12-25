import CoreGraphics
import Foundation
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import SystemKit

/// An element of a leased window as an agent may see it.
public struct ElementSnapshot: Hashable, Sendable {
    public let ref: ElementRef
    /// The accessibility role; `AXSecureTextField` for a secure text field, whose value is never read.
    public let role: String
    public let label: String?
    public let value: String?
    public let isEnabled: Bool
    /// The app answers with an error when asked for the name of the element, as it does every time, so `label` is nil. It can be addressed.
    public let isNameUnanswered: Bool
    /// Nil when the element cannot be selected.
    public let isSelected: Bool?
    /// Nil when the element cannot be expanded.
    public let isExpanded: Bool?
    /// In points, relative to the top left of the window.
    public let frame: CGRect?
    /// False when nothing tells the element from another one, such as one of two buttons without a
    /// name. No action on it begins, and observing again does not change that.
    public let isDistinct: Bool
}

/// Labels and values are the user's content. Descriptions and mirrors leave them out.
extension ElementSnapshot: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var customMirror: Mirror { Mirror(self, children: ["ref": ref, "role": role], displayStyle: .struct) }
    public var description: String { "\(role)(\(ref.token))" }
    public var debugDescription: String { description }
}

public struct WindowContent: Hashable, Sendable {
    /// In reading order; the first one is the window.
    public let elements: [ElementSnapshot]
    /// False when elements or parts of long texts were left out, or an element could not be read.
    public let isComplete: Bool
    /// What has to be closed before the rest of the window can be used. Nil also when that could not be read.
    public let blockedBy: WindowBlocker?
}

public enum AXPerceptionError: Error, Hashable, Sendable {
    case permissionMissing
    /// The app quit, or it shows no such window.
    case windowGone
    /// It is a tab that is not selected. Only the person can select it.
    case tabNotSelected
    /// The element is in the tab bar of the window. Only the person changes tabs.
    case tabBar
    /// Another window of the app has the same frame and title, as tabs with equal titles do.
    case ambiguousWindow
    /// The element was replaced or changed what it is, or it is not known which one is meant.
    case staleElement
    /// Nothing tells the element from another one. Observing again does not help.
    case indistinctElement
    /// The app did not answer or does not show the window, or its windows kept changing.
    case notReadable
    /// The app needs too long to tell all elements of the window. Observing again does not help.
    case windowTooLarge
}

/// Finds the accessibility window that shows a window; see `WindowCatalog.match`.
protocol WindowLocating: Sendable {
    func match(_ window: WindowRef) throws -> WindowMatch<AXWindow>
    /// Whether the window exists, shown or not. True also when that is not known.
    func isListed(_ window: WindowRef) -> Bool
    /// It takes a turn on the lane of the process, so never ask while holding one.
    func isUnselectedTab(_ window: WindowRef) async -> Bool
}

extension WindowCatalog: WindowLocating {
    func isListed(_ window: WindowRef) -> Bool { (try? windows())?.contains { $0.window == window } ?? true }
}

/// Reads and operates leased windows through accessibility, without changing the human's focus.
///
/// A reference names one element. It expires when an observation or an action finds that the element
/// was replaced, moved to another place in the tree, or has another role, label or identifier. A
/// reference stands for the element together with the texts and field values of every item it belongs
/// to, because a list may show another item in the same elements; see `Fingerprint`. The place counts
/// only among items with the same texts. When nothing tells an element from another one, no action
/// on it begins.
///
/// Two items with the same texts are the same to this driver. When a list shows a new one of them on top,
/// in the elements it already has, between the start of the first look and the action, the new one can be
/// pressed instead. Times do not count, so "Build failed, 5 min ago" and "Build failed, just now" are such
/// items. The same holds for a single table that is no item until a second one comes on top of it.
///
/// A new frame or state of the element itself does not end its reference, and neither
/// does a new value of a field.
///
/// The driver acts only on elements named by a reference: a point does not say which of two
/// overlapping elements is on top, and what is focused in a window
/// that is not key cannot be relied on.
///
/// Nothing in the tab bar of the window is operated, because only the person changes tabs; see
/// `requireOutsideOfTabBar`. A tab that is not selected is neither read nor operated, and nothing proves an action once its window is
/// no longer shown, because the person may have selected another tab.
///
/// A click is done when its expected condition came true, or when the element, the row or group it is in,
/// or the set of windows of the app and of the sheets, popovers and menus directly in the leased one
/// changed. Any other change in the window can happen by itself, and so can one that is only in the
/// numbers of a text, except in the value of the element. Without a condition the result is then uncertain.
///
/// Nothing here uses the menu bar. A native button, an item of a menu inside the window or of a toolbar
/// is pressed only while the window is the main one of its app, because without a target of its own it
/// sends its command there. In the app that the person uses that is never this window.
public final class AccessibilityDriver: Sendable {
    /// Waits between questions while the catalog answers that the window is changing. The lane is
    /// free meanwhile, because the catalog and the focus monitor need it to settle the matter.
    static let changedDelays: [Duration] = [.milliseconds(100), .milliseconds(200), .milliseconds(400), .milliseconds(800), .milliseconds(1600)]
    static let readTimeout = Duration.seconds(5)
    static let treeTimeout = Duration.seconds(2)
    /// A window that changes all the time is read at most this often by `waitFor`.
    static let waitPace = Duration.milliseconds(100)
    static let unansweredDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(3)]
    private static let longestText = 2000

    let calls: any AccessibilityCalls
    let windows: any WindowLocating
    let focus: any HumanFocusSource
    let lanes: ProcessLanes
    let clock: any EngineClock
    let limits: WindowTree.Limits
    /// Off until a measurement shows that it neither activates the app nor moves a window over one of
    /// another app; see `makeMain`.
    let makesWindowMain: Bool
    let references = References()
    let steps = StepsInFlight()
    let trail: EventTrail?

    /// `focus` and the services must be the ones the engine uses.
    public convenience init(services: SystemServices, clock: any EngineClock, trail: EventTrail? = nil) {
        self.init(
            calls: LiveAccessibilityCalls(), windows: services.catalog, focus: services.focus, lanes: services.lanes, clock: clock, trail: trail)
    }

    init(
        calls: any AccessibilityCalls, windows: any WindowLocating, focus: any HumanFocusSource, lanes: ProcessLanes,
        clock: any EngineClock, limits: WindowTree.Limits = WindowTree.Limits(), makesWindowMain: Bool = false, trail: EventTrail? = nil
    ) {
        self.trail = trail
        self.makesWindowMain = makesWindowMain
        self.calls = calls
        self.windows = windows
        self.focus = focus
        self.lanes = lanes
        self.clock = clock
        self.limits = limits
    }

    /// Reads the elements of the window and issues references to them.
    public func observe(_ window: WindowRef) async throws(AXPerceptionError) -> WindowContent {
        let (tree, blocker) = try await perceive(window) { [self] root in
            let tree = try readTree(root)
            return (tree, blocker(of: tree, pid: window.pid))
        }
        let references = references.record(tree, of: window)
        let origin = tree.nodes[0].frame?.origin ?? .zero
        var isClipped = false
        func clip(_ text: String?) -> String? {
            guard let text, text.count > Self.longestText else { return text }
            isClipped = true
            return String(text.prefix(Self.longestText))
        }
        let elements = tree.readingOrder.map { index in
            let content = tree.nodes[index].content
            return ElementSnapshot(
                ref: references[index].ref, role: content.role, label: clip(content.label), value: clip(content.value?.string),
                isEnabled: content.isEnabled, isNameUnanswered: content.unanswered.contains(.label), isSelected: content.isSelected,
                isExpanded: content.isExpanded,
                frame: tree.nodes[index].frame?.offsetBy(dx: -origin.x, dy: -origin.y),
                isDistinct: references[index].isDistinct
            )
        }
        return WindowContent(
            elements: elements, isComplete: tree.end == .complete && !isClipped && tree.contents.allSatisfy { $0.unread.isEmpty && $0.unanswered.isEmpty },
            blockedBy: blocker)
    }

    /// A sheet is directly in its window, where no page can claim to be one.
    private func blocker(of tree: WindowTree, pid: Int32) -> WindowBlocker? {
        if tree.nodes.contains(where: { $0.parent == 0 && $0.content.role == "AXSheet" }) { return .sheet }
        // Of two modal windows the later one can be used, and which one that is nobody says.
        guard (try? calls.isModal(tree.nodes[0].element)) == false else { return nil }
        let others = ((try? calls.windows(pid: pid)) ?? []).filter { $0 != tree.nodes[0].element }
        // The sheet of another window is modal too, and holds up only that one.
        let isHeldUp = others.contains { (try? calls.isModal($0)) == true && (try? calls.attributes(of: $0))?.role == "AXWindow" }
        return isHeldUp ? .dialog : nil
    }

    /// Returns once `condition` holds, by the rules of `Condition`. It looks again when the app reports
    /// a change; a change that the app does not report goes unseen. It has no timeout of its own and
    /// ends when its task is cancelled.
    public func waitFor(_ condition: Condition, in window: WindowRef) async throws(AXPerceptionError) -> Observation {
        let changes = Changes()
        var unanswered = 0
        while true {
            do throws(AXPerceptionError) {
                let judgement = try await perceive(window) { [self] root in
                    let subscribed = Result { try changes.subscribe { try calls.observeChanges(pid: window.pid, $0) } }
                    let tree = try readTree(for: condition, in: window, root: root)
                    let judgement = condition.judge(tree)
                    if judgement == .unknown, tree.end == .time { throw Problem.tooLarge }
                    if judgement != .holds { try subscribed.get() }
                    return judgement
                }
                unanswered = 0
                if judgement == .holds { return Observation("the condition holds") }
                guard await changes.next() else { throw .notReadable }
                try? await clock.sleep(until: clock.now + Self.waitPace)
            } catch {
                guard error == .notReadable, unanswered < Self.unansweredDelays.count,
                      (try? await clock.sleep(until: clock.now + Self.unansweredDelays[unanswered])) != nil
                else { throw error }
                unanswered += 1
            }
        }
    }

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    // MARK: - Used on the lane

    func readTree(_ root: AXElement, limits: WindowTree.Limits? = nil) throws(AXCallFailure) -> WindowTree {
        try WindowTree(below: root, calls: calls, limits: limits ?? self.limits, until: clock.now + Self.treeTimeout, clock: clock)
    }

    /// Finds the element again, starting at the window, and returns what it is now. `evidence` is all
    /// that `checkFingerprint` found to tell its item; the element itself is read last.
    func check(_ target: Referenced, root: AXElement, evidence: [Reading] = [], mustBeUnchanged: Bool = false) throws -> NodeContent {
        trail?.reach(.checkPath)
        try checkPath(target, root: root)
        do {
            try checkEvidence(evidence, of: target)
        } catch Problem.stale where mustBeUnchanged {
            throw Problem.textsChanged
        }
        trail?.reach(.checkContent)
        let content = try unlessGone { () throws(AXCallFailure) in try calls.describe(target.element).content }
        if let part = Self.mismatch(content, target.content) {
            trail?.reach(.checkContent, part: part)
            throw Problem.stale
        }
        return content
    }

    /// The part that makes an element read now another one than the target was, by name.
    static func mismatch(_ content: NodeContent, _ target: NodeContent) -> EventTrail.Part? {
        content.unmatched(by: target) ?? (TreeOutline.isSameText(content, target) ? nil : .textDiffers)
    }

    private func readAgain(_ element: AXElement, withChildren: Bool) throws -> (NodeContent, [AXElement]?) {
        try unlessGone { () throws(AXCallFailure) in
            guard withChildren else { return (try calls.describe(element).content, nil as [AXElement]?) }
            let (content, _, children) = try calls.describe(element, limit: limits.childrenPerElement)
            return (content, try children?.get().elements ?? [])
        }
    }

    func checkEvidence(_ evidence: [Reading], of target: Referenced) throws {
        let end = clock.now + Self.treeTimeout
        var known = Set(evidence.map(\.element))
        for before in evidence {
            let now: NodeContent, children: [AXElement]?
            do {
                (now, children) = try readAgain(before.element, withChildren: before.children != nil || before.isOfWindowButton)
            } catch Problem.stale where before.maybeGone {
                continue
            }
            guard clock.now < end else { throw Problem.tooLarge }
            trail?.reach(.checkChildren, role: now.role)
            guard before.isOfWindowButton || children == before.children else { throw Problem.stale }
            if before.isOfWindowButton {
                var new = children ?? []
                while let element = new.popLast() {
                    guard known.insert(element).inserted else { continue }
                    let (content, below) = try readAgain(element, withChildren: true)
                    guard clock.now < end else { throw Problem.tooLarge }
                    guard TreeOutline.saysNothing(content) else { throw target.told == nil ? Problem.stale : .textsChanged }
                    new += below ?? []
                }
            }
            trail?.reach(.checkTexts, role: now.role)
            guard TreeOutline.texts(of: now, isInPane: before.isInPane) == before.texts,
                  !now.unread.contains(.label), now.unanswered.contains(.label) == before.isNameUnanswered,
                  before.isInPane || !now.unread.contains(.value),
                  before.setting == nil || before.setting == now.value
            else { throw target.told == nil ? Problem.stale : .textsChanged }
        }
    }

    /// Throws unless the element is in the same item in `tree`, a look at the whole window.
    /// Returns the outline of `tree` and where the element is in it.
    func checkFingerprint(_ target: Referenced, in tree: WindowTree) throws -> (outline: TreeOutline, index: Int) {
        guard tree.end != .time else { throw Problem.tooLarge }
        let outline = TreeOutline(tree)
        guard let index = outline.index(of: target.element) else { throw Problem.stale }
        try checkFingerprint(target, at: index, in: outline)
        return (outline, index)
    }

    private func checkFingerprint(_ target: Referenced, at index: Int, in outline: TreeOutline) throws {
        let now = outline.fingerprint(of: index)
        guard now.certainty != .unread else {
            trail?.reach(.checkItem, part: outline.unreadPart(of: index) ?? .itemUnread)
            throw Problem.stale
        }
        guard now == target.fingerprint else {
            trail?.reach(.checkItem, part: .fingerprintDiffers)
            throw Problem.stale
        }
        guard now.certainty == .known else { throw Problem.indistinct }
    }

    /// The same before an action, which is also not performed when it would not be about what the
    /// person was told. With `mustBeUnchanged` the texts of its section, which is returned then, are those of the
    /// last rating.
    func checkItem(
        _ target: Referenced, in tree: WindowTree, mustBeUnchanged: Bool
    ) throws -> (outline: TreeOutline, index: Int, section: Section?, shown: [Shown]) {
        guard tree.end != .time else { throw Problem.tooLarge }
        let outline = TreeOutline(tree)
        guard let index = outline.index(of: target.element) else { throw Problem.stale }
        var section: Section?, shown: [Shown] = []
        if mustBeUnchanged {
            guard let told = target.told else { throw Problem.textsChanged }
            let found = try self.section(of: index, in: outline, isInWebContent: told.isInWebContent)
            try checkSection(found, of: target, in: tree)
            section = found
            shown = outline.shown(around: index, isOutsideOfWeb: told.isInWebContent == false)
            guard zip(shown, told.shown).allSatisfy({ $0.surroundings.stillShows($1) }) else { throw Problem.textsChanged }
        }
        guard target.told == nil || target.told?.surroundings == outline.surroundings(of: index) else { throw Problem.textsChanged }
        try checkFingerprint(target, at: index, in: outline)
        return (outline, index, section, shown)
    }

    /// Without `tree` the texts are read now.
    func checkSection(_ section: Section, of target: Referenced, in tree: WindowTree? = nil) throws {
        do {
            guard let told = target.told?.section, let now = try texts(of: section, target: target.element, in: tree)?.fingerprint,
                  now.stillShows(told)
            else { throw Problem.textsChanged }
        } catch let failure as AXCallFailure where failure == .invalidElement {
            throw Problem.textsChanged
        }
    }

    func checkPath(_ target: Referenced, root: AXElement) throws {
        guard root == target.window else { throw Problem.stale }
        for (parent, child) in zip(target.path, target.path.dropFirst()) {
            let children = try unlessGone { () throws(AXCallFailure) in
                try calls.children(of: parent, limit: limits.childrenPerElement).elements
            }
            guard children.contains(child) else { throw Problem.stale }
        }
    }

    func unlessGone<T>(_ read: () throws(AXCallFailure) -> T) throws -> T {
        do {
            return try read()
        } catch {
            if error == .invalidElement { throw Problem.stale }
            throw error
        }
    }

    func judge(_ condition: Condition, in window: WindowRef, root: AXElement) throws -> Judgement {
        condition.judge(try readTree(for: condition, in: window, root: root))
    }

    /// Throws `Problem.stale` when the element named by `within` cannot be found. Its label may have
    /// changed, because the condition can be about that label.
    private func readTree(for condition: Condition, in window: WindowRef, root: AXElement) throws -> WindowTree {
        guard let within = condition.within else { return try readTree(root) }
        guard let target = references.find(within, in: window) else { throw Problem.stale }
        try checkPath(target, root: root)
        let tree = try unlessGone { () throws(AXCallFailure) in try readTree(target.element) }
        guard tree.nodes[0].content.role == target.content.role else { throw Problem.stale }
        return tree
    }

    // MARK: - Turns

    /// Runs `body` with the accessibility window of `window` in one call on the lane.
    func perceive<T: Sendable>(
        _ window: WindowRef, _ body: @escaping @Sendable (AXElement) throws -> T
    ) async throws(AXPerceptionError) -> T {
        do {
            return try await whileChanging(until: clock.now + Self.readTimeout) { [self] deadline in
                try await lanes.withTurn(for: window.pid, until: deadline) { turn in
                    try await turn.call(until: deadline) { [self] in try body(locate(window)) }
                }
            }
        } catch {
            throw await explain(Problem(error, isTrusted: calls.isTrusted), window).perceptionError
        }
    }

    /// The app does not show every window that exists: not an unselected tab, and not one on another Space.
    func explain(_ problem: Problem, _ window: WindowRef) async -> Problem {
        guard problem == .gone || problem == .ambiguous else { return problem }
        if await windows.isUnselectedTab(window) { return .tabNotSelected }
        return problem == .gone && windows.isListed(window) ? .notShown : problem
    }

    /// The element of the window. Run it on the lane.
    func locate(_ window: WindowRef) throws -> AXElement {
        switch try windows.match(window) {
        case .one(let found): return found.element
        case .notFound: throw Problem.gone
        case .ambiguous: throw Problem.ambiguous
        case .changed: throw Problem.changing
        }
    }

    /// Repeats `attempt` while the window cannot be told yet.
    func whileChanging<T>(until deadline: Moment, _ attempt: (Moment) async throws -> T) async throws -> T {
        for delay in Self.changedDelays {
            do {
                return try await attempt(deadline)
            } catch Problem.changing {
                guard clock.now + delay < deadline else { break }
                try await clock.sleep(until: clock.now + delay)
            }
        }
        return try await attempt(deadline)
    }
}

/// Why something could not be read, or why an action did not begin.
enum Problem: Error, Hashable {
    case permissionMissing, gone, notShown, tabNotSelected, tabBar, ambiguous, changing, stale, textsChanged, indistinct, tooLarge, humanPresent, commandGoesElsewhere, otherControl, unsupported, noAnswer, cancelled

    init(_ error: any Error, isTrusted: Bool) {
        switch error {
        case let problem as Problem: self = problem
        case is CancellationError, LaneError.notStarted(.cancelled): self = .cancelled
        case LaneError.notStarted(.processExited), LaneError.abandoned(.processExited): self = .gone
        case let failure as AXCallFailure where failure == .permissionMissing: self = .permissionMissing
        default: self = isTrusted ? .noAnswer : .permissionMissing
        }
    }

    var perceptionError: AXPerceptionError {
        switch self {
        case .permissionMissing: .permissionMissing
        case .gone: .windowGone
        case .tabNotSelected: .tabNotSelected
        case .tabBar: .tabBar
        case .ambiguous: .ambiguousWindow
        case .stale, .textsChanged: .staleElement
        case .indistinct: .indistinctElement
        case .tooLarge: .windowTooLarge
        case .notShown, .changing, .humanPresent, .commandGoesElsewhere, .otherControl, .unsupported, .noAnswer, .cancelled: .notReadable
        }
    }
}

/// Wakes one waiting task when an app reports changes. Any number of them before it waits count as one.
final class Changes: Sendable {
    private let stream: AsyncStream<Void>
    private let changed: AsyncStream<Void>.Continuation
    private let subscription = Mutex<(any Sendable)?>(nil)

    init() { (stream, changed) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1)) }

    /// Subscribes unless that was done before.
    func subscribe(_ observe: (@escaping @Sendable () -> Void) throws -> any Sendable) rethrows {
        guard subscription.withLock({ $0 == nil }) else { return }
        let observation = try observe { [changed] in changed.yield() }
        subscription.withLock { $0 = observation }
    }

    /// False when `finish` was called or the task is cancelled.
    func next() async -> Bool {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next() != nil
    }

    func finish() { changed.finish() }
}
