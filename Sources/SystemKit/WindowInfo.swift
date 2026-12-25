import CoreGraphics
import SeatCore

public struct WindowInfo: Hashable, Sendable {
    public let window: WindowRef
    /// In global points, origin at the top left of the main display.
    public let frame: CGRect
    /// Nil when the window has no title or Screen Recording is not granted.
    public let title: String?
    /// 0 for ordinary windows; panels, menus and the Dock use others.
    public let layer: Int
    public let isOnScreen: Bool
    public let appName: String?
    public let bundleIdentifier: String?
    /// When the owning process started; tells a reused process identifier from the original. Nil when
    /// the system did not say, which is no evidence of a different process.
    public let processStart: ProcessStart?

    init(
        window: WindowRef, frame: CGRect, title: String? = nil, layer: Int = 0, isOnScreen: Bool = true,
        appName: String? = nil, bundleIdentifier: String? = nil, processStart: ProcessStart? = nil
    ) {
        self.window = window
        self.frame = frame
        self.title = title
        self.layer = layer
        self.isOnScreen = isOnScreen
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.processStart = processStart
    }
}

/// The start time of a process since 1970. Two processes that used the same identifier one after the
/// other differ in it.
public struct ProcessStart: Hashable, Sendable {
    public let seconds: UInt64
    public let microseconds: UInt64

    public init(seconds: UInt64, microseconds: UInt64) {
        self.seconds = seconds
        self.microseconds = microseconds
    }

    /// Of the process that has this identifier now. Nil when there is none or the system does not say.
    public init?(of pid: Int32) {
        guard let start = LiveWindowServer.processStart(pid) else { return nil }
        self = start
    }
}

/// Lists every window of the login session, or nil when the window server gives no answer.
protocol WindowServer: Sendable {
    func windows() -> [WindowInfo]?
}
