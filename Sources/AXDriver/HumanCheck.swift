import SeatCore
import SystemKit

extension AccessibilityDriver {
    struct HumanState: Sendable {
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
    /// app and window server disagree about frames. A sheet counts as the window it belongs to. An
    /// action that is a command of the app also needs the window to be the one that receives them.
    ///
    /// While the app is in front, the last thing it reads is the focused window. Otherwise it is whether
    /// the app is in front by now. So a person who arrives before the last read is noticed.
    func requireHumanElsewhere(_ root: AXElement, pid: Int32, needsCommands: Bool) throws -> HumanState {
        var elsewhere: AXElement?
        for _ in 0..<4 {
            let state = try humanState(pid: pid)
            if state.mayBeInFront, state.focused == root { throw Problem.humanPresent }
            if needsCommands, state.focused != root { throw Problem.unsupported }
            guard state.mayBeInFront, let focused = state.focused, focused != elsewhere else {
                if try state.isFrontmost || !calls.isFrontmost(pid: pid) { return state }
                continue
            }
            if try isInside(focused, root) { throw Problem.humanPresent }
            elsewhere = focused
        }
        // The human keeps changing windows.
        throw Problem.humanPresent
    }

    private func isInside(_ window: AXElement, _ root: AXElement) throws -> Bool {
        var element = window
        for _ in 0..<limits.depth {
            guard let parent = try calls.element(.parent, of: element) else { return false }
            if parent == root { return true }
            element = parent
        }
        return true
    }
}
