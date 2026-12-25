import CoreGraphics
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import SystemKit

/// Who is in front and how the windows lie, before and after an event.
protocol EventDesk: Sendable {
    /// With everybody who was in front since `mark`; without one, only with who is now. Nil when it cannot be read.
    func scene(since mark: HumanFocusMark?) -> EventScene?
    /// Whether the person used something in the last moment that can switch the app: a mouse button or a modifier. Plain
    /// typing does not count, because it goes on while a click of ours does its harm.
    func personMayHaveSwitched(within limit: Duration) -> Bool
}

struct EventScene: Sendable {
    struct Place: Sendable {
        /// Names the app also after it was started again.
        let app: String
        let start: ProcessStart?
        let isOnScreen: Bool
    }

    let focus: HumanFocusTrail
    /// On every Space, in no order that is known.
    let windows: [WindowInfo]
    /// Those on the screen, from front to back.
    let order: [WindowRef]

    var frontApp: Int32? { focus.current.frontApp }

    func place(of window: WindowRef) -> Place? {
        windows.first { $0.window == window }.map {
            Place(app: $0.bundleIdentifier ?? "process \($0.window.pid)", start: $0.processStart, isOnScreen: $0.isOnScreen)
        }
    }

    /// What changed for the person, also if it is back by now: their keys of that moment went elsewhere. What cannot be
    /// read counts as changed.
    /// `after` was taken since the mark of this one. The person can have done it themselves, so this is what the receipt
    /// names, and `isPause` decides what follows from it.
    func disturbances(until after: EventScene?, by pid: Int32) -> Set<Disturbance> {
        guard let after, let frontApp else { return [.activation, .windowOrder] }
        var found: Set<Disturbance> = []
        if after.focus.focuses.contains(where: { $0.frontApp != frontApp }) { found.insert(.activation) }
        let known = Set(order), behindBefore = othersBehind(pid), behindAny = behindBefore.values.reduce(into: Set()) { $0.formUnion($1) }
        for (window, others) in after.othersBehind(pid) {
            // A new window of the app, such as a dialog, may lie where one of its windows was.
            let allowed = behindBefore[window] ?? behindAny
            if !others.intersection(known).isSubset(of: allowed) { found.insert(.windowOrder) }
        }
        return found
    }

    /// Whether the app gets no more events after `disturbances` found these. Not when another app came to the front that
    /// the person may have switched to. For the app of the click, and for the order, nobody can tell.
    func isPause(_ found: Set<Disturbance>, until after: EventScene?, by pid: Int32, personMayHaveSwitched: Bool) -> Bool {
        guard personMayHaveSwitched, found == [.activation], let after else { return !found.isEmpty }
        return after.focus.focuses.contains { $0.frontApp == nil || $0.frontApp == pid }
    }

    /// For each window of the process, the windows of other apps behind it.
    private func othersBehind(_ pid: Int32) -> [WindowRef: Set<WindowRef>] {
        var others: Set<WindowRef> = [], behind: [WindowRef: Set<WindowRef>] = [:]
        for window in order.reversed() {
            if window.pid == pid { behind[window] = others } else { others.insert(window) }
        }
        return behind
    }
}

struct LiveEventDesk: EventDesk {
    let services: SystemServices

    func scene(since mark: HumanFocusMark?) -> EventScene? {
        // First, so that a change while the windows are read is in the history after the mark.
        let focus = services.focus.trail(since: mark)
        guard let windows = try? services.catalog.windows(),
              let shown = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]]
        else { return nil }
        let order = shown.compactMap { entry -> WindowRef? in
            guard let id = entry[kCGWindowNumber] as? UInt32, let pid = entry[kCGWindowOwnerPID] as? Int32 else { return nil }
            return WindowRef(pid: pid, windowID: id)
        }
        return EventScene(focus: focus, windows: windows, order: order)
    }

    func personMayHaveSwitched(within limit: Duration) -> Bool {
        let events: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .flagsChanged]
        return events.contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) <= limit / .seconds(1) }
    }
}

/// What the driver learned from its own events. Only for as long as the app runs.
public final class EventMemory: Sendable {
    struct View: Hashable, Sendable {
        let window: WindowRef
        let identity: String
    }

    private static let keptViews = 200

    private struct State {
        var paused: Set<String> = []
        var ignoring: [View] = []
    }

    private let state = Mutex(State())

    /// Apps that get no more events, because something changed for the person at the time of one.
    public var pausedApps: Set<String> { state.withLock { $0.paused } }

    /// Only for a choice of the person. Nothing offers it yet.
    public func allowAgain(_ app: String) { state.withLock { _ = $0.paused.remove(app) } }

    func isPaused(_ app: String) -> Bool { state.withLock { $0.paused.contains(app) } }
    func pause(_ app: String) { state.withLock { _ = $0.paused.insert(app) } }

    func ignoresClicks(_ view: View) -> Bool { state.withLock { $0.ignoring.contains(view) } }

    func note(_ view: View, wasIgnored: Bool) {
        state.withLock { state in
            state.ignoring.removeAll { $0 == view }
            guard wasIgnored else { return }
            state.ignoring.append(view)
            if state.ignoring.count > Self.keptViews { state.ignoring.removeFirst() }
        }
    }
}
