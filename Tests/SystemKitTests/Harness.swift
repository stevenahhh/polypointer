import ApplicationServices
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
@testable import SystemKit

enum Fixture {
    static let editor: Int32 = 100
    static let browser: Int32 = 200
    static let a = WindowRef(pid: editor, windowID: 1)
    static let b = WindowRef(pid: editor, windowID: 2)
    static let page = WindowRef(pid: browser, windowID: 3)
    static let frameA = CGRect(x: 0, y: 30, width: 400, height: 300)
    static let frameB = CGRect(x: 500, y: 30, width: 400, height: 300)
    static let framePage = CGRect(x: 100, y: 100, width: 800, height: 600)

    static let infoA = info(a, frameA, "A")
    static let infoB = info(b, frameB, "B")
    static let infoPage = info(page, framePage, "Page")
    /// Distinct pids give distinct element references; no process is contacted.
    static let shownA = shown(1, frameA, "A")
    static let shownB = shown(2, frameB, "B")
    static let shownPage = shown(3, framePage, "Page")

    static func info(
        _ window: WindowRef, _ frame: CGRect, _ title: String?, start: UInt64? = 1, onScreen: Bool = true
    ) -> WindowInfo {
        WindowInfo(
            window: window, frame: frame, title: title, isOnScreen: onScreen,
            processStart: start.map { ProcessStart(seconds: $0, microseconds: 0) })
    }

    static func shown(_ element: Int32, _ frame: CGRect, _ title: String?) -> AXWindow {
        AXWindow(element: AXElement(AXUIElementCreateApplication(element)), title: title, frame: frame)
    }
}

/// The wired services over fakes: the editor with windows A and B, the browser with one page.
struct Harness: Sendable {
    let clock = FakeClock()
    let server = FakeWindowServer([Fixture.infoA, Fixture.infoB, Fixture.infoPage])
    let accessibility = FakeAccessibility()
    let services: SystemServices

    init() {
        services = SystemServices(clock: clock, server: server, accessibility: accessibility)
        accessibility.setWindows([Fixture.shownA, Fixture.shownB], pid: Fixture.editor)
        accessibility.setWindows([Fixture.shownPage], pid: Fixture.browser)
        accessibility.setFocused(Fixture.shownA, pid: Fixture.editor)
        accessibility.setFocused(Fixture.shownPage, pid: Fixture.browser)
    }

    var catalog: WindowCatalog { services.catalog }
    var focus: HumanFocusMonitor { services.focus }
    var lanes: ProcessLanes { services.lanes }

    func watch(_ window: WindowRef) async throws -> WindowWatch {
        try await within { try await catalog.watch(window) }
    }

    func activate(_ pid: Int32) async throws {
        focus.appActivated(pid)
        try await settle()
    }

    func settle() async throws { try await within { await focus.settled() } }

    /// Lets the pending retry of the focus monitor run and waits for its end.
    func retry(after delay: Duration = .milliseconds(100)) async throws {
        try await clock.waitForSleeper(in: delay)
        clock.advance(by: delay)
        try await settle()
    }

    /// Both windows of the editor at the frame of A, so only a title could tell them apart.
    func stack(title: String?) {
        server.set([Fixture.info(Fixture.a, Fixture.frameA, title), Fixture.info(Fixture.b, Fixture.frameA, title)])
        accessibility.setFocused(Fixture.shown(1, Fixture.frameA, title), pid: Fixture.editor)
        accessibility.setWindows(
            [Fixture.shown(1, Fixture.frameA, title), Fixture.shown(2, Fixture.frameA, title)], pid: Fixture.editor)
    }

    static func tab(_ title: String?, _ isSelected: Bool) -> AXTab { AXTab(title: title, isSelected: isSelected) }

    /// A and B are tabs of one window, and one of them is selected.
    func showTabs(titleOfB: String = "B", selectsB: Bool = false) {
        server.set([
            Fixture.info(Fixture.a, Fixture.frameA, "A", onScreen: !selectsB),
            Fixture.info(Fixture.b, Fixture.frameA, titleOfB, onScreen: selectsB), Fixture.infoPage,
        ])
        let front = selectsB ? Fixture.shown(2, Fixture.frameA, titleOfB) : Fixture.shownA
        accessibility.setWindows([front], pid: Fixture.editor)
        accessibility.setTabs([Self.tab("A", !selectsB), Self.tab(titleOfB, selectsB)], of: front)
    }

    /// The window server moves A away. The app reports it only after `appReportsMoveOfA`.
    func serverMovesA(title: String?, bOnScreen: Bool = true) {
        server.set([
            Fixture.info(Fixture.a, Fixture.frameB, title),
            Fixture.info(Fixture.b, Fixture.frameA, title, onScreen: bOnScreen),
        ])
    }

    func appReportsMoveOfA(title: String?) {
        accessibility.setFocused(Fixture.shown(1, Fixture.frameB, title), pid: Fixture.editor)
        accessibility.setWindows(
            [Fixture.shown(1, Fixture.frameB, title), Fixture.shown(2, Fixture.frameA, title)], pid: Fixture.editor)
    }

    func next(of stream: AsyncStream<WindowRef>) async throws -> WindowRef? {
        try await within { await stream.first { _ in true } }
    }

    /// Every close reported so far, in order.
    func closes() async throws -> [WindowRef] {
        let sentinel = WindowRef(pid: 999, windowID: 999)
        server.set([Fixture.info(sentinel, .zero, nil)])
        try catalog.windows()
        services.processExited(sentinel.pid)
        return try await within {
            var closed: [WindowRef] = []
            for await window in catalog.closedWindows {
                if window == sentinel { break }
                closed.append(window)
            }
            return closed
        }
    }
}
