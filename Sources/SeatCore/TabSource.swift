/// Knows which windows macOS shows as tabs of one window. Only the selected tab is on the screen, and
/// only the person selects one.
public protocol TabSource: Sendable {
    /// Whether the window is certain to be a tab that is not selected. False also when that is not known.
    func isUnselectedTab(_ window: WindowRef) async -> Bool
    /// The other tabs of its window, as far as they are certain.
    func otherTabs(of window: WindowRef) async -> Set<WindowRef>
}
