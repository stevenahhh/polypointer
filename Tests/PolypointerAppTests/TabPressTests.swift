import CoreGraphics
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import Synchronization
import Testing
@testable import PolypointerApp
@testable import SystemKit

/// Presses in the window that the catalog finds, as a driver does.
private final class MatchingBackend: InputBackend {
    let kind = BackendKind.accessibility
    let catalog = Shared<WindowCatalog?>(nil)
    private let state = Mutex<[AXElement]>([])

    var pressed: [AXElement] { state.withLock { $0 } }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer() }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        guard case .one(let found)? = try? catalog.value?.match(permit.window) else { throw .notDispatched(.staleElement) }
        try permit.authorize(texts: .compared)
        state.withLock { $0.append(found.element) }
        return Delivery(proof: .verified(Observation("pressed")), guardReport: .clean)
    }

    func releaseAll(seat: SeatID) async {}
}

/// The person has just selected the second tab. The app shows it, and the window server still lists the
/// first one, which the agent leases, on screen: the frames of the logged step "C selected, late".
@MainActor
@Suite struct TabPressTests {
    struct Tabs: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let listed: (first: String?, second: String?)
        let shownSecond: String?
        let bar: (first: String, second: String)
    }

    nonisolated static let mixes = [
        Tabs(testDescription: "different titles", listed: ("B", "C"), shownSecond: "C", bar: ("B", "C")),
        Tabs(testDescription: "equal titles", listed: ("B", "B"), shownSecond: "B", bar: ("B", "B")),
        Tabs(testDescription: "titles not listed", listed: (nil, nil), shownSecond: "C", bar: ("B", "C")),
        Tabs(testDescription: "equal titles, tabs with names of their own", listed: ("B", "B"), shownSecond: "B", bar: ("One", "Two")),
        Tabs(testDescription: "the selected window has no title", listed: ("B", ""), shownSecond: nil, bar: ("B", "C")),
    ]

    enum NewTab: CaseIterable {
        case notListedYet, listedWithoutATitle, listed
    }

    /// The person opens a new tab, which has the title of the leased one. The app shows it, and the window
    /// server still has the leased one in front.
    @Test(arguments: NewTab.allCases, [false, true])
    func aPressForTheLeasedTabNeverLandsInANewOne(_ newTab: NewTab, isWatched: Bool) async throws {
        let backend = MatchingBackend()
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]))
        backend.catalog.set(app.catalog)
        let frame = CGRect(x: 180, y: 159, width: 420, height: 424)
        func info(_ window: WindowRef, _ title: String, _ isOnScreen: Bool) -> WindowInfo {
            WindowInfo(
                window: window, frame: frame, title: title, isOnScreen: isOnScreen, appName: "App",
                bundleIdentifier: "com.example.editor", processStart: ProcessStart(seconds: 1, microseconds: 0))
        }
        let others = Desk.others.filter { $0.window != Desk.second }, leased = info(Desk.first, "B", true)
        let shown = AXWindow(element: Desk.shownFirst.element, title: "B", frame: frame)
        func openTab() {
            let listed: [WindowInfo] = switch newTab {
            case .notListedYet: []
            case .listedWithoutATitle: [info(Desk.second, "", false)]
            case .listed: [info(Desk.second, "B", false)]
            }
            app.server.set([leased] + listed + others)
            let front = AXWindow(element: Desk.shownSecond.element, title: "B", frame: frame)
            app.accessibility.show([front], pid: Desk.first.pid)
            app.accessibility.setTabs([AXTab(title: "B", isSelected: false), AXTab(title: "B", isSelected: true)], of: front)
        }

        app.server.set([leased] + others)
        app.accessibility.show([shown], pid: Desk.first.pid)
        if !isWatched { openTab() }
        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        if isWatched {
            try await eventually("the window is watched") { app.accessibility.isWatching(shown) }
            openTab()
        }
        try await eventually("the focus is known") { await app.isFocusKnown() }
        let receipt = try await agent.call("click", ["target": ["element": "e1"]])
        #expect(receipt["outcome"] as? String == "refused")
        #expect(backend.pressed.isEmpty)
        await app.stop()
    }

    @Test(arguments: mixes)
    func aPressForTheLeasedTabNeverLandsInTheOther(_ tabs: Tabs) async throws {
        let backend = MatchingBackend()
        let app = try TestApp(drivers: Drivers(backends: [backend], readers: [HarmlessReader()]))
        backend.catalog.set(app.catalog)
        let frame = CGRect(x: 180, y: 159, width: 420, height: 424)
        func info(_ window: WindowRef, _ title: String?, _ x: Double, _ isOnScreen: Bool) -> WindowInfo {
            WindowInfo(
                window: window, frame: CGRect(x: x, y: 159, width: 420, height: 424), title: title, isOnScreen: isOnScreen,
                appName: "App", bundleIdentifier: "com.example.editor", processStart: ProcessStart(seconds: 1, microseconds: 0))
        }
        app.server.set([info(Desk.first, tabs.listed.first, 180, true), info(Desk.second, tabs.listed.second, 640, false)]
            + Desk.others.filter { $0.window != Desk.second })
        let front = AXWindow(element: Desk.shownSecond.element, title: tabs.shownSecond, frame: frame)
        app.accessibility.show([front], pid: Desk.first.pid)
        app.accessibility.setTabs(
            [AXTab(title: tabs.bar.first, isSelected: false), AXTab(title: tabs.bar.second, isSelected: true)], of: front)

        try await app.start()
        let agent = try await app.agent(leasing: Desk.first)
        try await eventually("the focus is known") { await app.isFocusKnown() }
        let receipt = try await agent.call("click", ["target": ["element": "e1"]])
        #expect(receipt["outcome"] as? String == "refused")
        #expect(backend.pressed.isEmpty)
        await app.stop()
    }
}
