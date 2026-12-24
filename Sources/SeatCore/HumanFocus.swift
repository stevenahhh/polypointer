/// Which window receives the human's keys, as far as it is known. There is no shortcut from this
/// to an optional window: `Proximity(target:humanFocus:)` is how to judge a target.
public enum HumanFocus: Hashable, Sendable {
    case window(WindowRef)
    /// Known: no window receives the human's keys. `frontApp` is the active app, if there is one.
    case noKeyWindow(frontApp: Int32?)
    /// Not known. With `frontApp`, only the window is unknown and it belongs to that app; without
    /// it, any window may be the human's.
    case unknown(frontApp: Int32?)

    public var frontApp: Int32? {
        switch self {
        case .window(let window): window.pid
        case .noKeyWindow(let pid), .unknown(let pid): pid
        }
    }
}

/// A point in the history of one `HumanFocusSource`.
public struct HumanFocusMark: Hashable, Sendable {
    let position: UInt64
}

/// A stretch of focus history, oldest first. It is never empty.
public struct HumanFocusTrail: Sendable {
    public let focuses: [HumanFocus]
    /// Marks the last entry.
    public let mark: HumanFocusMark

    public var current: HumanFocus { focuses[focuses.count - 1] }
}

/// The bounded history a `HumanFocusSource` keeps. Not synchronized; the source guards it.
public struct HumanFocusLog: Sendable {
    static let capacity = 64

    private var entries: [HumanFocus]
    private var firstPosition: UInt64 = 0

    public init(_ focus: HumanFocus) { entries = [focus] }

    public mutating func record(_ focus: HumanFocus) {
        guard focus != entries.last else { return }
        entries.append(focus)
        if entries.count > Self.capacity {
            entries.removeFirst()
            firstPosition += 1
        }
    }

    /// The entry at `mark` and everything after it; without a mark, the last entry only. History
    /// that was dropped reads as unknown.
    public func trail(since mark: HumanFocusMark?) -> HumanFocusTrail {
        let last = HumanFocusMark(position: firstPosition + UInt64(entries.count) - 1)
        guard let mark else { return HumanFocusTrail(focuses: entries.suffix(1), mark: last) }
        guard (firstPosition...last.position).contains(mark.position) else {
            return HumanFocusTrail(focuses: [.unknown(frontApp: nil)] + entries, mark: last)
        }
        return HumanFocusTrail(focuses: Array(entries[Int(mark.position - firstPosition)...]), mark: last)
    }
}

/// Follows the human's focus for the engine, which reads it at admission and before every event.
/// - A change is in the trail as soon as the system's notification of it was handled. A visit to a
///   window stays in the trail after the human left it.
/// - From a notification until the new window is identified, the focus is `unknown`.
/// - During a guard's focus borrow the trail shows the human's window (the one the guard
///   restores), never the borrowed one.
/// - During a takeover of the pointer that the human approved, the trail shows where the human was when it
///   started, because its clicks can move the focus. The guard ends it at the first input of the human.
/// - Reads are synchronous, never wait for another process and are safe from any thread. The
///   source is kept current by observers, never by polling.
///
/// The engine promises that it authorizes no event once the trail shows that, since the action was
/// admitted, the human was or may have been in the target window, or was in a place where the
/// guard plan did not fit. It cannot promise more than the trail knows. Public APIs send their
/// notifications after the change and with no bound on the delay, so an event can still be
/// authorized, and a key of the human can reach the new window, between a change and its
/// notification. A focus change without a notification is never seen.
public protocol HumanFocusSource: Sendable {
    /// The focus at `mark` and every later one, read in one step; without a mark, the current one.
    func trail(since mark: HumanFocusMark?) -> HumanFocusTrail
}
