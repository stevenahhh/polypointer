import CoreGraphics
import SeatCore

public enum WindowMatch<Found: Sendable>: Sendable {
    case notFound
    case one(Found)
    /// More than one window fits. The caller must refuse, never pick.
    case ambiguous
    /// A window moved, or changed otherwise, while the two sides were compared, or the two sides disagree
    /// about a window on screen. Ask again.
    case changed

    func map<Other>(_ transform: (Found) throws -> Other) rethrows -> WindowMatch<Other> {
        switch self {
        case .notFound: .notFound
        case .one(let found): .one(try transform(found))
        case .ambiguous: .ambiguous
        case .changed: .changed
        }
    }
}

extension WindowMatch: Equatable where Found: Equatable {}

/// The windows of one process, read through accessibility.
struct AXWindows: Equatable, Sendable {
    /// Nil when the app answers that it has none.
    let focused: AXWindow?
    let all: [AXWindow]
}

/// Pairs accessibility windows with window server windows by process, frame and title. Public
/// APIs offer no shared identifier.
enum WindowMatching {
    /// A difference below one point is rounding.
    private static let tolerance: CGFloat = 1

    /// Unique in both directions: `candidate` fits exactly one listed window, and no other
    /// accessibility window of the process fits that one.
    static func window(
        for candidate: AXWindow, among all: [AXWindow], pid: Int32, in listed: [WindowInfo]
    ) -> WindowMatch<WindowRef> {
        let found = single(listed.filter { $0.window.pid == pid && fits(candidate, $0) })
        guard case .one(let info) = found else { return found.map(\.window) }
        let isShared = all.contains { $0.element != candidate.element && fits($0, info) }
        return isShared ? .ambiguous : .one(info.window)
    }

    static func accessibilityWindow(
        for window: WindowRef, among candidates: [AXWindow], in listed: [WindowInfo]
    ) -> WindowMatch<AXWindow> {
        guard let info = listed.first(where: { $0.window == window }) else { return .notFound }
        let found = single(candidates.filter { fits($0, info) })
        guard case .one(let candidate) = found else { return found }
        let back = self.window(for: candidate, among: candidates, pid: window.pid, in: listed)
        return back == .one(window) ? found : .ambiguous
    }

    private static func single<T: Sendable>(_ found: [T]) -> WindowMatch<T> {
        switch found.count {
        case 0: .notFound
        case 1: .one(found[0])
        default: .ambiguous
        }
    }

    /// A missing or empty title is unknown and fits any title, which can only add ambiguity.
    static func fits(_ candidate: AXWindow, _ info: WindowInfo) -> Bool {
        guard isSame(candidate.frame, info.frame) else { return false }
        guard let left = candidate.title, let right = info.title, !left.isEmpty, !right.isEmpty else { return true }
        return left == right
    }

    static func isSame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < tolerance && abs(a.minY - b.minY) < tolerance
            && abs(a.width - b.width) < tolerance && abs(a.height - b.height) < tolerance
    }
}

/// What the app shows, paired with what the window server lists.
extension WindowCatalog {
    func find(_ window: WindowRef) throws -> (match: WindowMatch<AXWindow>, shown: [AXWindow]) {
        let before = try accessibility.windows(pid: window.pid)
        let listed = try windows()
        let found = WindowMatching.accessibilityWindow(for: window, among: before, in: listed)
        if case .one(let shown) = found, !Self.isOnScreen(window, in: listed),
           !accessibility.isPutAway(shown, pid: window.pid) {
            return (.changed, before)
        }
        // Read before the second answer, which then shows a switch in between.
        let mayBeAnother = if case .one(let shown) = found { try mayBeAnotherTab(window, of: shown, in: listed) } else { false }
        let after = try accessibility.windows(pid: window.pid)
        guard found == WindowMatching.accessibilityWindow(for: window, among: after, in: listed) else {
            return (.changed, after)
        }
        if case .one = found { return (mayBeAnother ? .ambiguous : found, after) }
        // The app shows every window on screen, so when none fits, one side is ahead of the other. While a
        // window opens, the window server lists the frames of the animation and the app the final one.
        if case .notFound = found, Self.isOnScreen(window, in: listed) { return (.changed, after) }
        guard before == after else { return (.changed, after) }
        if case .notFound = found { return (rememberedMatch(of: window, in: listed, notNamed: after), after) }
        return (found, after)
    }

    private func mayBeAnotherTab(_ window: WindowRef, of shown: AXWindow, in listed: [WindowInfo]) throws -> Bool {
        guard let info = listed.first(where: { $0.window == window }) else { return false }
        return TabRules.mayBeAnotherTab(info, of: shown, bars: try accessibility.tabBars(of: shown), in: listed)
    }

    private static func isOnScreen(_ window: WindowRef, in listed: [WindowInfo]) -> Bool {
        listed.contains { $0.window == window && $0.isOnScreen }
    }

    /// Where the human is while `pid` is in front, by the same rule as `match` and blocking like it.
    /// Nil when the answers do not settle it. `shown` is what the app answered last.
    func focus(of pid: Int32) throws -> (focus: HumanFocus?, shown: [AXWindow]) {
        let before = try read(pid)
        let listed = try windows()
        let focus = Self.focus(before, pid: pid, in: listed)
        var mayBeAnother = false
        if case .window(let window)? = focus, let focused = before.focused {
            mayBeAnother = try mayBeAnotherTab(window, of: focused, in: listed)
        }
        let after = try read(pid)
        let isStable = before.focused == after.focused && focus == Self.focus(after, pid: pid, in: listed)
        return (isStable && !mayBeAnother ? focus : nil, after.all)
    }

    private func read(_ pid: Int32) throws -> AXWindows {
        AXWindows(focused: try accessibility.focusedWindow(pid: pid), all: try accessibility.windows(pid: pid))
    }

    private static func focus(_ shown: AXWindows, pid: Int32, in listed: [WindowInfo]) -> HumanFocus? {
        guard let focused = shown.focused else {
            // Some apps name no window although one is key, so an app with a window on screen is unknown.
            let hasWindow = listed.contains { $0.window.pid == pid && $0.isOnScreen }
            return hasWindow ? nil : .noKeyWindow(frontApp: pid)
        }
        let match = WindowMatching.window(for: focused, among: shown.all, pid: pid, in: listed)
        guard case .one(let window) = match, isOnScreen(window, in: listed) else { return nil }
        return .window(window)
    }
}
