import AppKit
import SeatCore
import struct SeatCore.WindowRef // QuickDraw declares a type of the same name.
import SeatEngine
import Synchronization
import Testing
@testable import CaptureDriver
@testable import MCPHost
@testable import OverlayUI
@testable import PolypointerApp
@testable import SystemKit

enum Desk {
    static let person = WindowRef(pid: 300, windowID: 9)
    static let first = WindowRef(pid: 100, windowID: 1)
    static let second = WindowRef(pid: 100, windowID: 2)
    static let passwords = WindowRef(pid: 200, windowID: 3)

    /// Distinct pids give distinct element references; no process is contacted.
    static let shownPerson = AXWindow(element: AXElement(AXUIElementCreateApplication(1)), title: "Mail", frame: frame(0))
    static let shownFirst = AXWindow(element: AXElement(AXUIElementCreateApplication(2)), title: "A", frame: frame(1))
    static let shownSecond = AXWindow(element: AXElement(AXUIElementCreateApplication(3)), title: "B", frame: frame(2))

    static func frame(_ place: Int) -> CGRect { CGRect(x: 500 * place, y: 30, width: 400, height: 300) }

    static func info(_ window: WindowRef, _ title: String, _ place: Int, _ app: String?, layer: Int = 0) -> WindowInfo {
        WindowInfo(
            window: window, frame: frame(place), title: title, layer: layer, appName: "App", bundleIdentifier: app,
            processStart: ProcessStart(seconds: 1, microseconds: 0)
        )
    }

    static let others = [
        info(person, "Mail", 0, "com.example.mail"), info(second, "B", 2, "com.example.editor"),
        info(passwords, "Vault", 3, "com.apple.keychainaccess"),
        info(WindowRef(pid: 100, windowID: 4), "Palette", 4, "com.example.editor", layer: 3),
    ]

    /// The first two windows as tabs of one window.
    static func tabs(selected: WindowRef, titleOfSecond: String = "B") -> [WindowInfo] {
        let tabs = [(first, "A"), (second, titleOfSecond)].map { window, title in
            WindowInfo(
                window: window, frame: frame(1), title: title, isOnScreen: window == selected, appName: "App",
                bundleIdentifier: "com.example.editor", processStart: ProcessStart(seconds: 1, microseconds: 0))
        }
        return tabs + others.filter { $0.window != second }
    }

    static func windows(firstApp: String? = "com.example.editor") -> [WindowInfo] { [info(first, "A", 1, firstApp)] + others }
}

final class StuckLook: Sendable {
    let isAsked = Shared(false)
    private let gate = DispatchSemaphore(value: 0)

    func pass() {
        isAsked.set(true)
        gate.wait()
        gate.signal()
    }

    func free() { gate.signal() }
}

@MainActor
private final class FakeSessionObserver {
    let handler: @MainActor (StopCause) -> Void
    let personIsBack: @MainActor () -> Void
    init(_ handler: @escaping @MainActor (StopCause) -> Void, _ personIsBack: @escaping @MainActor () -> Void) {
        (self.handler, self.personIsBack) = (handler, personIsBack)
    }
}

/// The app as it is composed, with fakes only where it meets the system.
@MainActor
final class TestApp {
    static let agentIdentity = LaunchIdentity.team(identifier: "com.example.agent", team: "TEAM1")

    let clock = TestClock()
    let server = FakeWindowServer()
    let accessibility = FakeAccessibility()
    let peers = FakePeers(TestApp.agentIdentity)
    let surface = FakePromptSurface()
    let registrar = FakeRegistrar()
    let access = FakePermissionAccess()
    let isFirstStart: Shared<Bool>
    private(set) var pagesOpened = 0
    /// What the app gave to the overlay.
    private(set) var part: AppPart?
    let directory: String
    private var edges: AppEdges!
    private let uptime = Shared<TimeInterval>(1000)
    let appKit = FakeAppKit()
    let processEnded = Shared(false)
    /// Runs before the server opens.
    var beforeServer: @Sendable () async -> Void = {}
    private(set) var delegate: AppDelegate?
    private(set) var composition: Composition!
    private(set) var quits = 0
    let sessionStop = Shared<StopCause?>(nil)
    let timeAsleep = Shared(Duration.zero)
    /// Holds the engine up while it looks at the session.
    let stuckLook = Shared<StuckLook?>(nil)
    let waits = FakeWaits()
    /// Hears nothing once the app drops it, like the one of the system.
    private weak var sessionObserver: FakeSessionObserver?
    private let first: TestApp?

    init(
        drivers: Drivers = Drivers(), connect: ((SystemServices, any EngineClock) -> Drivers)? = nil, refusal: HostRefusal? = nil, capabilities: CapabilityReport = CapabilityReport(json: nil, osBuild: "X"),
        environment: [String: String] = [:], hiding hidden: Set<WindowRef> = [], delegated: Bool = false, firstStart: Bool = false, arguments: [String] = [],
        beside first: TestApp? = nil,
        onProcessEnd: @escaping @Sendable () -> Void = {}
    ) throws {
        self.first = first
        isFirstStart = Shared(firstStart)
        var template = Array((NSTemporaryDirectory() + "pp-XXXXXX").utf8CString)
        directory = String(cString: try #require(mkdtemp(&template)))
        server.set(Desk.windows())
        accessibility.show([Desk.shownPerson], pid: Desk.person.pid)
        accessibility.show([Desk.shownFirst, Desk.shownSecond], pid: Desk.first.pid)

        let services = SystemServices(clock: clock, server: server, accessibility: accessibility)
        var edges = AppEdges(
            clock: clock, services: services,
            capture: WindowCapture(
                screen: ForbiddenScreen(), lookup: LiveWindowLookup(catalog: services.catalog), clock: clock, timeout: .seconds(5)
            ),
            peers: refusal.map { .failure($0) } ?? .success(peers)
        )
        edges.endpoint = SocketEndpoint(path: (first?.directory ?? directory) + "/run/s")
        edges.hides = { hidden.contains($0) }
        edges.capabilities = capabilities
        edges.environment = environment
        edges.drivers = connect?(services, clock) ?? drivers
        edges.text = AppText(languages: ["en"])
        edges.makeOverlay = { [unowned self, clock, surface, registrar, access, uptime] control, directory, _, _, app in
            part = app
            let ticker = FakeTicker(), names = SeatNames(directory: directory, text: Localizer(preferences: ["en"]))
            let policy = HardwareInputPolicy(uptime: { uptime.value }, timeSince: { _ in 0 })
            return SeatOverlay(
                control: control, clock: clock, names: names,
                deck: CursorDeck(
                    ticker: ticker, displays: { [] }, reduceMotion: { true }, measure: { _ in 60 },
                    makeSurface: { _ in FakeCursorSurface() }
                ),
                ticker: ticker, registrar: registrar,
                prompts: PromptCenter(clock: clock, timeout: .seconds(60), engineTimeout: .seconds(60), policy: policy, surface: surface),
                promptPanel: nil, permissions: PermissionCenter(access: access), app: app
            )
        }
        edges.startServices = { $0.focus.appActivated(Desk.person.pid) }
        // The rest of `start` shows the menu bar item.
        edges.startOverlay = { $0.follow() }
        edges.firstStart = FirstStart(isNow: { [isFirstStart] in isFirstStart.value }, end: { [isFirstStart] in isFirstStart.set(false) })
        edges.openPage = { [unowned self] _ in pagesOpened += 1 }
        edges.startServer = { [unowned self] server, endpoint throws(EndpointError) in
            await beforeServer()
            try await server.start(at: endpoint)
        }
        edges.awakeClock = clock
        edges.session = SessionEdge(
            observe: { [unowned self] handler, personIsBack in
                let observer = FakeSessionObserver(handler, personIsBack)
                sessionObserver = observer
                return observer
            },
            stopCause: { [sessionStop, stuckLook] in
                stuckLook.value?.pass()
                return sessionStop.value
            },
            timeAsleep: { [timeAsleep] in timeAsleep.value }
        )
        edges.waitForEnd = { [waits] in waits.wait(for: $0, $1) }
        edges.endProcess = { [processEnded] in
            processEnded.set(true)
            onProcessEnd()
        }
        self.edges = edges
        guard delegated else {
            composition = try Composition(edges, quit: { [unowned self] in quits += 1 })
            return
        }
        let delegate = AppDelegate(makeEdges: { edges }, appKit: appKit.asEnd, arguments: arguments)
        appKit.delegate = delegate
        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        self.delegate = delegate
        composition = delegate.composition
    }

    deinit { try? FileManager.default.removeItem(atPath: directory) }

    var services: SystemServices { edges.services }
    var host: SeatHost { composition.host }
    var catalog: WindowCatalog { edges.services.catalog }
    var overlay: SeatOverlay { composition.overlay }
    var socket: String { (first?.directory ?? directory) + "/run/s" }
    var menuTitles: [String] { composition.menu.items().map(\.title) }

    func start() async throws {
        if delegate == nil { await composition.start() }
        try await eventually("agents can connect") { composition.menu.connections == .open }
    }

    /// Answers the prompt on the screen as the person's mouse would.
    func answer(_ choice: PromptChoice) async throws -> PromptSubject {
        try await eventually("a prompt is shown") { surface.current != nil }
        let prompt = try #require(surface.current)
        uptime.set(uptime.value + 1)
        let click = InputFacts(sourcePID: 0, sourceStateID: 1, userData: 0, timestamp: uptime.value)
        overlay.prompts.mouseDown(choice, prompt: prompt.id, input: click)
        overlay.prompts.mouseUp(choice, prompt: prompt.id, input: click)
        return prompt.subject
    }

    /// An agent the person let in.
    func agent(leasing window: WindowRef? = nil) async throws -> Agent {
        let agent = try Agent(path: socket)
        async let refusal = agent.initialize()
        _ = try await answer(.approve)
        try #require(try await refusal == nil)
        if let window {
            let answer = try await agent.call("window_lease", ["window_id": Int(window.windowID)])
            #expect(answer["leased_window_id"] as? Int == Int(window.windowID))
        }
        return agent
    }

    func report(_ cause: StopCause) { sessionObserver?.handler(cause) }
    func reportThatThePersonIsBack() { sessionObserver?.personIsBack() }

    /// As the person does it, from the menu and with a click on the prompt.
    func resume() async throws {
        try await eventually("the menu offers to resume") { overlay.menuItems[2].isEnabled }
        let resumed = try #require(overlay.askToResume())
        _ = try await answer(.approve)
        await resumed.value
    }

    /// The engine refuses every action until then.
    func isFocusKnown() async -> Bool {
        let trail = edges.services.focus.trail(since: nil)
        return trail.current == .window(Desk.person)
    }

    func pictureError(of window: WindowRef) async -> PerceptionError? {
        let observer = Observer(drivers: edges.drivers, capture: edges.capture, host: host)
        do throws(PerceptionError) { _ = try await observer.observe(window, includeImage: true) } catch { return error }
        return nil
    }

    /// The first two windows are tabs of one window. An app that is late still shows the other tab.
    func selectTab(_ selected: WindowRef, titleOfSecond: String = "B", appIsLate: Bool = false) {
        server.set(Desk.tabs(selected: selected, titleOfSecond: titleOfSecond))
        let showsFirst = (selected == Desk.first) != appIsLate
        let second = AXWindow(element: Desk.shownSecond.element, title: titleOfSecond, frame: Desk.frame(1))
        let front = showsFirst ? Desk.shownFirst : second
        accessibility.show([front], pid: Desk.first.pid)
        accessibility.setTabs(
            [AXTab(title: "A", isSelected: showsFirst), AXTab(title: titleOfSecond, isSelected: !showsFirst)], of: front)
    }

    var rememberedTabs: Set<WindowRef> { composition.keeper.unwatchedTabs.withLock { $0 } }

    func leases() async -> [WindowRef] { await host.snapshot().seats.compactMap(\.lease) }

    func stop() async { await composition.shutDown() }
}
