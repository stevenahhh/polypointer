import SeatCore
import SystemKit

extension AccessibilityDriver {
    struct HumanState {
        let mayBeInFront: Bool
        let isFrontmost: Bool
        let focused: AXElement?

        func disturbances(since before: HumanState) -> Set<Disturbance> {
            var found: Set<Disturbance> = []
            if before.mayBeInFront, focused != before.focused { found.insert(.keyWindow) }
            if isFrontmost, !before.isFrontmost { found.insert(.activation) }
            return found
        }
    }

    func humanState(pid: Int32) throws -> HumanState {
        let isFrontmost = try calls.isFrontmost(pid: pid)
        let front = focus.trail(since: nil).current.frontApp
        return HumanState(
            mayBeInFront: isFrontmost || front == nil || front == pid, isFrontmost: isFrontmost,
            focused: try calls.focusedWindow(pid: pid))
    }

    /// Asks the app itself, because the matched element can belong to the window of the human while
    /// app and window server disagree about frames. A sheet of the window counts as the window.
    @discardableResult
    func requireHumanElsewhere(_ root: AXElement, pid: Int32) throws -> HumanState {
        let state = try humanState(pid: pid)
        guard state.mayBeInFront, let focused = state.focused else { return state }
        if focused == root { throw Problem.humanPresent }
        if try calls.children(of: root, limit: limits.childrenPerElement).elements.contains(focused) { throw Problem.humanPresent }
        return state
    }
}
