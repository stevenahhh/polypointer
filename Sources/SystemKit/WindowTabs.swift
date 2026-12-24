import CoreGraphics
import SeatCore

/// One entry of a tab bar as accessibility describes it.
struct AXTab: Hashable, Sendable {
    let title: String?
    let isSelected: Bool
}

struct TabGroup: Equatable, Sendable {
    let selected: WindowRef
    let unselected: Set<WindowRef>
}

/// macOS keeps every tab as a window of its own and orders out all but the selected one. So the window
/// server lists an unselected tab like a window that is minimized, on another Space or closed but kept,
/// and accessibility does not show it at all. What tells it apart is the tab bar of the selected one.
enum TabRules {
    /// The windows with a tab bar that explains hidden windows. A hidden tab stays at the frame where it was
    /// shown last, so only its title tells. A title counts only if one tab bar has it and exactly as many
    /// hidden windows as unselected tabs do, because a window on another Space can have it too.
    static func groups(
        pid: Int32, shown: [(window: AXWindow, bars: [[AXTab]])], in listed: [WindowInfo]
    ) -> [TabGroup] {
        let tabbed = shown.compactMap { entry in tabBar(entry.bars, of: entry.window).map { (window: entry.window, bar: $0) } }
        let own = listed.filter { $0.window.pid == pid && $0.layer == 0 }
        return tabbed.compactMap { front in
            let others = shown.map(\.window).filter { $0.element != front.window.element }
            let selected = own.filter { $0.isOnScreen && WindowMatching.fits(front.window, $0) }
            guard selected.count == 1, !others.contains(where: { WindowMatching.fits($0, selected[0]) }) else { return nil }

            var unselected: Set<WindowRef> = []
            for (title, tabs) in Dictionary(grouping: front.bar.filter { !$0.isSelected }, by: \.title) {
                guard let title, !title.isEmpty else { continue }
                let isInAnotherBar = tabbed.contains { other in
                    other.window.element != front.window.element && other.bar.contains { !$0.isSelected && $0.title == title }
                }
                let hidden = own.filter { !$0.isOnScreen && $0.title == title }
                let isShown = hidden.contains { info in others.contains { WindowMatching.fits($0, info) } }
                if hidden.count == tabs.count, !isShown, !isInAnotherBar { unselected.formUnion(hidden.map(\.window)) }
            }
            return unselected.isEmpty ? nil : TabGroup(selected: selected[0].window, unselected: unselected)
        }
    }

    /// The one tab bar of the window itself, if there is one.
    static func tabBar(_ bars: [[AXTab]], of window: AXWindow) -> [AXTab]? {
        let own = bars.filter { isTabBar($0, of: window) }
        return own.count == 1 ? own[0] : nil
    }

    /// Whether the window listed as `info` may be another tab of the shown one. Right after a switch the
    /// window server still lists the tab that was selected before, at the frame where the app shows the new one.
    /// Only titles tell the two apart: both must be known, and neither another tab nor a hidden window of the app
    /// may share them. Each of the two finds what the other misses: a tab can have a name of its own, and the
    /// window of a new tab may not be listed yet. Tabs inside a window look the same and are refused with it.
    static func mayBeAnotherTab(_ info: WindowInfo, of shown: AXWindow, bars: [[AXTab]], in listed: [WindowInfo]) -> Bool {
        guard bars.contains(where: { $0.count > 1 }) else { return false }
        guard let title = shown.title, !title.isEmpty, info.title?.isEmpty == false else { return true }
        if bars.contains(where: { bar in bar.contains { !$0.isSelected && $0.title == info.title } }) { return true }
        return listed.contains {
            $0.window.pid == info.window.pid && $0.window != info.window && $0.layer == 0 && !$0.isOnScreen && $0.title == title
        }
    }

    /// An app can have tabs inside its window too. Only in a tab bar of windows does the selected tab
    /// have the title of the window.
    private static func isTabBar(_ tabs: [AXTab], of window: AXWindow) -> Bool {
        let selected = tabs.filter(\.isSelected)
        guard tabs.count > 1, selected.count == 1, let title = window.title, !title.isEmpty else { return false }
        return selected[0].title == title
    }
}

extension WindowCatalog: TabSource {
    private static let tabTimeout = Duration.seconds(1)

    public func isUnselectedTab(_ window: WindowRef) async -> Bool {
        guard let info = info(of: window), !info.isOnScreen else { return false }
        return await tabGroups(around: info).contains { $0.unselected.contains(window) }
    }

    public func otherTabs(of window: WindowRef) async -> Set<WindowRef> {
        guard let info = info(of: window) else { return [] }
        let groups = await tabGroups(around: info).map { $0.unselected.union([$0.selected]) }
        return groups.first { $0.contains(window) }?.subtracting([window]) ?? []
    }

    private func info(of window: WindowRef) -> WindowInfo? { (try? windows())?.first { $0.window == window } }

    /// Only what is certain, so nothing when the app does not answer in time.
    private func tabGroups(around info: WindowInfo) async -> [TabGroup] {
        let pid = info.window.pid, deadline = clock.now + Self.tabTimeout
        // Tabs are at least one window on screen and one that is not.
        guard info.layer == 0, let listed = try? windows(),
              listed.contains(where: { $0.window.pid == pid && $0.layer == 0 && $0.isOnScreen != info.isOnScreen })
        else { return [] }
        let groups = try? await lanes.withTurn(for: pid, until: deadline) { turn in
            try await turn.call(until: deadline) { [self] in
                let before = try tabBars(of: accessibility.windows(pid: pid))
                let listed = try windows()
                let after = try tabBars(of: accessibility.windows(pid: pid))
                let groups = TabRules.groups(pid: pid, shown: before, in: listed)
                return groups == TabRules.groups(pid: pid, shown: after, in: listed) ? groups : []
            }
        }
        return groups ?? []
    }

    /// Without asking the app, for a window whose element is gone. The element of a hidden tab stays, so
    /// this is for apps that do otherwise, and it covers only a tab that was not moved since.
    static func mayBeTab(_ info: WindowInfo, among listed: some Sequence<WindowInfo>) -> Bool {
        info.layer == 0 && listed.contains {
            $0.window.pid == info.window.pid && $0.layer == 0 && $0.isOnScreen != info.isOnScreen
                && WindowMatching.isSame($0.frame, info.frame)
        }
    }

    /// It blocks on calls into the process.
    private func tabBars(of shown: [AXWindow]) throws -> [(window: AXWindow, bars: [[AXTab]])] {
        try shown.map { ($0, try accessibility.tabBars(of: $0)) }
    }
}
