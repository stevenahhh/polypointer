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
    /// Nil unless one window at `frame` has a tab bar that explains the hidden windows there. A title
    /// counts only if exactly as many hidden windows have it as unselected tabs, because a window on
    /// another Space can have the same title and frame.
    static func group(
        at frame: CGRect, pid: Int32, shown: [(window: AXWindow, bars: [[AXTab]])], in listed: [WindowInfo]
    ) -> TabGroup? {
        let tabbed = shown.compactMap { entry -> (window: AXWindow, bar: [AXTab])? in
            let bars = entry.bars.filter { isTabBar($0, of: entry.window) }
            return bars.count == 1 ? (entry.window, bars[0]) : nil
        }
        guard tabbed.count == 1, let front = tabbed.first else { return nil }
        let others = shown.map(\.window).filter { $0.element != front.window.element }
        let here = listed.filter { isCandidate($0, at: frame, pid: pid) }
        let selected = here.filter { $0.isOnScreen && WindowMatching.fits(front.window, $0) }
        guard selected.count == 1, !others.contains(where: { WindowMatching.fits($0, selected[0]) }) else { return nil }

        var unselected: Set<WindowRef> = []
        for (title, tabs) in Dictionary(grouping: front.bar.filter { !$0.isSelected }, by: \.title) {
            guard let title, !title.isEmpty else { continue }
            let hidden = here.filter { !$0.isOnScreen && $0.title == title }
            let isShown = hidden.contains { info in others.contains { WindowMatching.fits($0, info) } }
            if hidden.count == tabs.count, !isShown { unselected.formUnion(hidden.map(\.window)) }
        }
        return unselected.isEmpty ? nil : TabGroup(selected: selected[0].window, unselected: unselected)
    }

    static func isCandidate(_ info: WindowInfo, at frame: CGRect, pid: Int32) -> Bool {
        info.window.pid == pid && info.layer == 0 && WindowMatching.isSame(info.frame, frame)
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
        return await tabGroup(of: info)?.unselected.contains(window) == true
    }

    public func otherTabs(of window: WindowRef) async -> Set<WindowRef> {
        guard let info = info(of: window), let group = await tabGroup(of: info) else { return [] }
        let all = group.unselected.union([group.selected])
        return all.contains(window) ? all.subtracting([window]) : []
    }

    private func info(of window: WindowRef) -> WindowInfo? { (try? windows())?.first { $0.window == window } }

    /// Nil when it is not certain, also when the app does not answer in time.
    private func tabGroup(of info: WindowInfo) async -> TabGroup? {
        guard let listed = try? windows(), Self.mayBeTab(info, among: listed) else { return nil }
        let pid = info.window.pid, deadline = clock.now + Self.tabTimeout
        let group = try? await lanes.withTurn(for: pid, until: deadline) { turn in
            try await turn.call(until: deadline) { [self] in
                let before = try tabBars(at: info.frame, among: accessibility.windows(pid: pid))
                let listed = try windows()
                let after = try tabBars(at: info.frame, among: accessibility.windows(pid: pid))
                let group = TabRules.group(at: info.frame, pid: pid, shown: before, in: listed)
                return group == TabRules.group(at: info.frame, pid: pid, shown: after, in: listed) ? group : nil
            }
        }
        return group ?? nil
    }

    /// Without asking the app: a selected and an unselected tab have the same frame.
    static func mayBeTab(_ info: WindowInfo, among listed: some Sequence<WindowInfo>) -> Bool {
        info.layer == 0 && listed.contains {
            TabRules.isCandidate($0, at: info.frame, pid: info.window.pid) && $0.isOnScreen != info.isOnScreen
        }
    }

    /// The tab bars of the windows at `frame`. It blocks on calls into the process.
    func tabBars(at frame: CGRect, among shown: [AXWindow]) throws -> [(window: AXWindow, bars: [[AXTab]])] {
        try shown.filter { WindowMatching.isSame($0.frame, frame) }.map { ($0, try accessibility.tabBars(of: $0)) }
    }
}
