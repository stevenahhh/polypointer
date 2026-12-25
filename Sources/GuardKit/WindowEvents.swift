import AppKit
import SeatCore
import SystemKit

/// A point in a window of another process, and which process that is.
public struct WindowSpot: Hashable, Sendable {
    public let window: SeatCore.WindowRef
    /// When the process started, because its identifier can belong to another one by now.
    public let start: ProcessStart
    /// From the upper left corner of the window.
    public let point: CGPoint

    public init(window: SeatCore.WindowRef, start: ProcessStart, point: CGPoint) {
        (self.window, self.start, self.point) = (window, start, point)
    }
}

/// Builds every event into another process, for the guard and for the watchdog. A click that Core Graphics builds
/// arrives without a window, and then a view that was pressed never hears of the release. Only an event that began
/// as an NSEvent names its window. It needs no main thread, which can hang.
enum WindowEvents {
    /// The first NSEvent that is made from a CGEvent fills a table of the system that no lock protects, and two threads
    /// that do it at once end the process. So it happens once, and everybody else waits for it.
    static let isReady: Bool = {
        let event = NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
            clickCount: 1, pressure: 1
        )?.cgEvent
        return event.flatMap { NSEvent(cgEvent: $0) } != nil
    }()

    static func leftButton(isDown: Bool, at spot: WindowSpot) -> CGEvent? {
        let event = mouse(isDown ? .leftMouseDown : .leftMouseUp, at: spot)
        event?.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(spot.window.windowID))
        event?.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(spot.window.windowID))
        return event.flatMap { names($0, spot) ? $0 : nil }
    }

    /// Positive lines show what is further up. No interface makes a scroll that names its window, but a movement
    /// that does keeps it when it becomes a scroll. The fields for the window under the pointer stay out: in a
    /// scroll they mean something else.
    static func scroll(lines: Int, at spot: WindowSpot) -> CGEvent? {
        guard let event = mouse(.mouseMoved, at: spot) else { return nil }
        event.type = .scrollWheel
        event.setDoubleValueField(.scrollWheelEventDeltaAxis1, value: Double(lines))
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(lines))
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(lines) * 10)
        return names(event, spot) ? event : nil
    }

    /// Reads it back, because an event for another window would be the worst mistake here.
    static func names(_ event: CGEvent, _ spot: WindowSpot) -> Bool {
        isReady && NSEvent(cgEvent: event)?.windowNumber == Int(spot.window.windowID)
            && abs(event.location.x - spot.point.x) <= 1 && abs(event.location.y - spot.point.y) <= 1
    }

    private static func mouse(_ type: NSEvent.EventType, at spot: WindowSpot) -> CGEvent? {
        guard isReady else { return nil }
        // For a window of another process NSEvent only turns the point over, by the height of the main display.
        let turned = CGPoint(x: spot.point.x, y: CGDisplayBounds(CGMainDisplayID()).height - spot.point.y)
        let isClick = type != .mouseMoved
        let event = NSEvent.mouseEvent(
            with: type, location: turned, modifierFlags: [], timestamp: 0, windowNumber: Int(spot.window.windowID), context: nil,
            eventNumber: 0, clickCount: isClick ? 1 : 0, pressure: type == .leftMouseDown ? 1 : 0
        )?.cgEvent
        event?.setSource(CGEventSource(stateID: .privateState))
        event?.timestamp = 0
        // The keys that the person holds are not part of it.
        event?.flags = []
        return event
    }
}
