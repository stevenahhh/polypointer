import CoreGraphics
import Darwin
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import SystemKit

/// Who is in front and how the windows lie, before and after an event.
protocol EventDesk: Sendable {
    /// With everybody who was in front since `mark`; without one, only with who is now. Nil when it cannot be read.
    func scene(since mark: HumanFocusMark?) -> EventScene?
    /// What the person used in the last moment that can switch the app. Plain typing does not count, because it goes on
    /// while a click of ours does its harm.
    func person(within limit: Duration) -> PersonTrace
    func isRunning(_ pid: Int32) -> Bool
}

struct EventScene: Sendable {
    struct Place: Sendable {
        /// Names the app also after it was started again.
        let app: String
        let appName: String?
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
            Place(app: $0.bundleIdentifier ?? "process \($0.window.pid)", appName: $0.appName, start: $0.processStart, isOnScreen: $0.isOnScreen)
        }
    }

    /// What changed for the person, also if it is back by now: their keys of that moment went elsewhere. What cannot be
    /// read counts as changed.
    /// `after` was taken since the mark of this one. The person can have done it themselves, so this is what the receipt
    /// names, and `pause` decides what follows from it.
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

    func person(within limit: Duration) -> PersonTrace {
        func since(_ events: CGEventType...) -> Double {
            events.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
        }
        // In this order, so that a movement during these questions counts as one after the press.
        let pointer = CGEvent(source: nil)?.location
        let sinceMove = since(.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged)
        var trace = PersonTrace(
            pointer: pointer, sinceMove: sinceMove, sinceModifier: since(.flagsChanged),
            sincePress: since(.leftMouseDown, .rightMouseDown, .otherMouseDown), within: limit)
        // The number of a swipe between Spaces, which no header names. If it is wrong, such a swipe sets off a pause.
        trace.swiped = CGEventType(rawValue: 30).map { since($0) <= limit / .seconds(1) } ?? false
        return trace
    }

    func isRunning(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
}

/// What the driver learned from its own events. Only for as long as the app runs.
public final class EventMemory: Sendable {
    struct View: Hashable, Sendable {
        let window: WindowRef
        let identity: String
    }

    private static let keptViews = 200

    private struct State {
        var paused: [EventPause] = []
        var ignoring: [View] = []
    }

    private let state = Mutex(State())

    /// Apps that get no more events, because something changed for the person at the time of one. The oldest first.
    public var pauses: [EventPause] { state.withLock { $0.paused } }
    public var pausedApps: Set<String> { Set(pauses.map(\.app)) }

    /// Only for a choice of the person. Nothing offers it yet.
    public func allowAgain(_ app: String) { state.withLock { $0.paused.removeAll { $0.app == app } } }

    func isPaused(_ app: String) -> Bool { pauses.contains { $0.app == app } }

    /// The first reason stays, since later ones can come from clicks that had begun by then.
    func pause(_ pause: EventPause) {
        state.withLock { state in
            if !state.paused.contains(where: { $0.app == pause.app }) { state.paused.append(pause) }
        }
    }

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
