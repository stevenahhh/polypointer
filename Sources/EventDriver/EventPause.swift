import CoreGraphics
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SystemKit

/// Why an app gets no more clicks and scrolls until the person allows them again.
public struct EventPause: Hashable, Sendable {
    public enum Change: Hashable, Sendable, CaseIterable {
        /// The app itself came to the front, if only for a moment.
        case appCameForward
        case otherAppCameForward
        /// A window of the app came in front of a window of another app.
        case windowCameForward
        /// It could not be read who was in front.
        case notKnown
    }

    public enum Cause: Hashable, Sendable, CaseIterable {
        /// The person used no mouse button and no modifier then, and did not swipe to another Space.
        case click
        /// It cannot be told whether it was the person or the click.
        case personOrClick
    }

    /// What `EventMemory.allowAgain` takes: the bundle identifier, or another name for a process without one.
    public let app: String
    /// What the app calls itself, so it is untrusted text.
    public let appName: String?
    public let change: Change
    public let cause: Cause
}

/// What the person did with their devices around an event. It never says which key.
struct PersonTrace: Sendable {
    var usedButton = false
    var usedModifier = false
    /// To another Space.
    var swiped = false
    /// Where they pressed a button. Nil when the pointer has moved since, because then nothing tells where it was.
    var pressedAt: CGPoint?

    var mayHaveSwitched: Bool { usedButton || usedModifier || swiped }
}

extension PersonTrace {
    /// From the place of the pointer and the seconds since each kind of input. A click of the driver moves no pointer.
    init(pointer: CGPoint?, sinceMove: Double, sinceModifier: Double, sincePress: Double, within limit: Duration) {
        let limit = limit / .seconds(1)
        usedButton = sincePress <= limit
        usedModifier = sinceModifier <= limit
        pressedAt = usedButton && sinceMove >= sincePress ? pointer : nil
    }
}

extension EventScene {
    /// Whether the app of `window` has to be left alone after what `disturbances` found, and why. It is not when the
    /// person did it, as far as that can be told, or when another app came to the front that they may have switched to.
    func pause(
        until after: EventScene?, by window: WindowRef, _ person: PersonTrace, isFrontAppRunning: Bool
    ) -> (change: EventPause.Change, cause: EventPause.Cause)? {
        guard let after, let frontApp else { return (.notKnown, .personOrClick) }
        let fronts = Set(after.focus.focuses.map(\.frontApp)).subtracting([frontApp])
        let isOrderChanged = disturbances(until: after, by: window.pid).contains(.windowOrder)
        guard !fronts.isEmpty || isOrderChanged else { return nil }
        // A click in one app does not end another one.
        guard isFrontAppRunning else { return nil }
        if let place = person.pressedAt, windowUnder(place, beside: window)?.pid == window.pid { return nil }
        // What the click brings forward does not take the clicked window off the screen, but another Space does.
        if person.swiped, after.place(of: window)?.isOnScreen == false { return nil }
        if !fronts.contains(window.pid), !isOrderChanged {
            guard !fronts.contains(nil) else { return (.notKnown, .personOrClick) }
            return person.mayHaveSwitched ? nil : (.otherAppCameForward, .click)
        }
        return (fronts.contains(window.pid) ? .appCameForward : .windowCameForward, person.mayHaveSwitched ? .personOrClick : .click)
    }

    /// The window that a click of the person reached before the event. The picture of the pointer is left out, and so is
    /// what lies over a whole window without taking clicks: macOS always has such a window over the screen.
    private func windowUnder(_ point: CGPoint, beside window: WindowRef) -> WindowRef? {
        let shown = Dictionary(windows.map { ($0.window, $0) }) { first, _ in first }
        guard let covered = shown[window]?.frame else { return nil }
        return order.first { next in
            guard let info = shown[next], info.frame.contains(point) else { return false }
            return info.layer <= 0 || info.layer < Int(CGWindowLevelForKey(.cursorWindow)) && !info.frame.contains(covered)
        }
    }
}
