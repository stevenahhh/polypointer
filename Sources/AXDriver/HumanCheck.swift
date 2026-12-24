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
    /// action that may send a command also needs the window to be the one that receives it.
    ///
    /// While the app is in front, the last thing it reads is the focused window. Otherwise it is whether
    /// the app is in front by now. So a person who arrives before the last read is noticed.
    func requireHumanElsewhere(_ root: AXElement, pid: Int32, needsCommands: Bool) throws -> HumanState {
        var elsewhere: AXElement?
        for _ in 0..<4 {
            let state: HumanState
            do {
                state = try humanState(pid: pid)
            } catch let failure as AXCallFailure where needsCommands && ![.permissionMissing, .invalidElement].contains(failure) {
                throw Problem.commandGoesElsewhere
            }
            if state.mayBeInFront, state.focused == root { throw Problem.humanPresent }
            if needsCommands { try requireCommands(root, pid: pid, focused: state.focused) }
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

    /// Throws unless the app sends commands to this window: it is the main one, and the key one is the same,
    /// a sheet of it or none. An answer that does not come is no such window.
    private func requireCommands(_ root: AXElement, pid: Int32, focused: AXElement?) throws {
        guard let main = try? calls.mainWindow(pid: pid), main == root else { throw Problem.commandGoesElsewhere }
        if let focused, focused != root, try !isInside(focused, root) { throw Problem.commandGoesElsewhere }
    }

    /// Makes the window the main one of an app that the person does not use. In the app they use it would
    /// come to the front. Whether it worked is read by the check that follows.
    func makeMain(_ root: AXElement, pid: Int32, unless stop: StopCheck) throws {
        let human = try requireHumanElsewhere(root, pid: pid, needsCommands: false)
        guard !human.mayBeInFront else { throw Problem.commandGoesElsewhere }
        guard !stop.isStopped else { throw Problem.cancelled }
        try? calls.set(.main, to: .number(1), of: root)
    }

    /// Whether pressing it may send a command to the key or main window of the app. A native button does so
    /// when it has no target of its own, and nothing shows whether it has one. So everything counts that is
    /// not known to act on itself, also a field with a press action, and in a toolbar everything does. Check
    /// boxes and radio buttons send an action the same way, and they change themselves, which would look like
    /// proof; where it goes is not measured. Web content does not, because its controls belong to the page.
    func maySendCommand(_ target: Referenced) -> Bool {
        guard let path = try? target.path.map({ try calls.attributes(of: $0) }), let element = path.last else { return true }
        if ["AXSlider", "AXDisclosureTriangle"].contains(element.role), !path.contains(where: { $0.role == "AXToolbar" }) { return false }
        return isInWebContent(target) != true
    }

    /// Selecting or closing a tab changes what the person sees and can hide the leased window, so nothing in
    /// the tab bar of the window is operated.
    ///
    /// The bar is a tab group directly in the window, where the tab view of an app can be too. That one is
    /// told by both of these: its selected tab has another title than the window, and it holds something
    /// else than tabs and buttons, its page. A tab can have a title of its own, so the title alone does not
    /// tell. In doubt it is the bar. A tab group deeper in the window is always one of the app.
    func requireOutsideOfTabBar(_ target: Referenced) throws {
        guard target.path.count > 1, try calls.attributes(of: target.path[1]).role == "AXTabGroup" else { return }
        guard let parts = try? calls.children(of: target.path[1], limit: limits.childrenPerElement).elements
            .map({ (element: $0, attributes: try calls.attributes(of: $0)) }),
            parts.contains(where: { !["AXRadioButton", "AXButton"].contains($0.attributes.role) }),
            let selected = try? parts.filter({ try $0.attributes.role == "AXRadioButton" && calls.value(of: $0.element)?.number == 1 }),
            selected.count == 1, let shown = selected[0].attributes.label, !shown.isEmpty,
            let title = try? calls.attributes(of: target.window).label, !title.isEmpty, title != shown
        else { throw Problem.tabBar }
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
