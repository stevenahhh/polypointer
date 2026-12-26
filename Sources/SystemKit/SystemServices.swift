import AppKit
import SeatCore

/// The system side of the app, wired once: a process that exits ends its lane, its windows and its
/// place as the human's app together.
public final class SystemServices: Sendable {
    public let lanes: ProcessLanes
    public let catalog: WindowCatalog
    public let focus: HumanFocusMonitor

    public convenience init(clock: any EngineClock) {
        self.init(clock: clock, server: LiveWindowServer(), accessibility: LiveAccessibility())
    }

    init(clock: any EngineClock, server: any WindowServer, accessibility: any AccessibilitySystem) {
        lanes = ProcessLanes(clock: clock)
        catalog = WindowCatalog(server: server, accessibility: accessibility, lanes: lanes, clock: clock)
        focus = HumanFocusMonitor(accessibility: accessibility, catalog: catalog, lanes: lanes, clock: clock)
    }

    /// Starts following the frontmost app. Call it once, before the engine accepts a seat; until
    /// then the focus is unknown and the engine refuses every action. The
    /// notifications arrive on the main run loop, for the life of the app.
    @MainActor public func start() {
        let workspace = NSWorkspace.shared
        let center = workspace.notificationCenter
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] in
            self?.focus.appActivated(Self.pid(in: $0))
        }
        center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil) { [weak self] in
            if let pid = Self.pid(in: $0) { self?.processExited(pid) }
        }
        center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.focus.spaceChanged()
            self?.catalog.learn()
        }
        focus.appActivated(workspace.frontmostApplication?.processIdentifier)
    }

    func processExited(_ pid: Int32) {
        lanes.processExited(pid)
        catalog.processExited(pid)
        focus.processExited(pid)
    }

    private static func pid(in notification: Notification) -> Int32? {
        (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
    }
}
