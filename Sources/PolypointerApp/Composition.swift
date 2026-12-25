import AppKit
import CaptureDriver
import MCPHost
import OverlayUI
import SeatCore
import SeatEngine
import SystemKit

/// Everything the app takes from outside. Tests replace these and nothing else.
struct AppEdges {
    typealias MakeOverlay = @MainActor (
        any SeatControl, any SeatDirectory, EngineLimits, Duration, AppPart
    ) -> SeatOverlay

    var clock: any EngineClock
    var services: SystemServices
    var capture: WindowCapture
    /// Without it nobody can connect.
    var peers: Result<any PeerVerifying, HostRefusal>
    var endpoint = SocketEndpoint.standard
    /// Windows that agents must not learn of, on top of those that are always hidden. It can only take windows away.
    var hides: @Sendable (SeatCore.WindowRef) -> Bool = { _ in false }
    var capabilities = CapabilityReport.bundled()
    var environment = ProcessInfo.processInfo.environment
    var drivers = Drivers()
    var text = AppText()
    var makeOverlay: MakeOverlay = { SeatOverlay(control: $0, directory: $1, limits: $2, promptTimeout: $3, app: $4) }
    var startServices: @MainActor (SystemServices) -> Void = { $0.start() }
    var startOverlay: @MainActor (SeatOverlay) -> Void = { $0.start() }
    var firstStart = FirstStart()
    var openPage: @MainActor (SeatOverlay) -> Void = { $0.openStartPage() }
    var startServer: @Sendable (SeatServer, SocketEndpoint) async throws(EndpointError) -> Void = { server, endpoint throws(EndpointError) in
        try await server.start(at: endpoint)
    }
    var session = SessionEdge.live
    /// For limits on how long a client may take.
    var awakeClock: any EngineClock = AwakeClock()
    /// Counts awake time.
    var waitForEnd: EngineControl.Wait = { $0.wait(timeout: .now() + $1 / .seconds(1)) == .success }
    /// At once, since whatever would still run at an orderly exit may be what hangs.
    var endProcess: @Sendable () -> Void = { _exit(1) }

    static func live() -> AppEdges {
        let clock = SystemEngineClock()
        let services = SystemServices(clock: clock)
        return AppEdges(
            clock: clock, services: services, capture: WindowCapture(catalog: services.catalog, clock: clock),
            peers: Result { () throws(HostRefusal) in try SignedRelayVerifier() },
            drivers: .included(services: services, clock: clock)
        )
    }
}

/// The whole app. It holds every long-lived object from here to the end of the process.
@MainActor
final class Composition {
    let host: SeatHost
    let control: EngineControl
    let overlay: SeatOverlay
    let menu: AppMenu
    private let edges: AppEdges
    let keeper: LeaseKeeper
    private let session: Session
    private let watch: MainThreadWatch
    private var sessionObserver: AnyObject?
    private let server: SeatServer?
    private var stopping: Task<Void, Never>?

    /// Fails when the deny list cannot be read: without it no window may be leased.
    init(_ edges: AppEdges, quit: @escaping @MainActor () -> Void) throws {
        let drivers = edges.drivers
        let denyList = try LeaseDenyList.bundled()
        let features = Features(report: edges.capabilities, environment: edges.environment, included: drivers.gated)
        let engineLimits = EngineLimits(), serverLimits = SeatServerLimits()
        let prompts = Prompts(connectionLimit: serverLimits.promptTimeout)
        let listings = Listings(catalog: edges.services.catalog)

        let session = Session(edges.session)
        let host = SeatHost(
            backends: drivers.backends, humanFocus: edges.services.focus, denyList: denyList, clock: edges.clock,
            classifier: TargetClassifier(drivers: drivers), gate: prompts, guardPolicy: drivers.guardPolicy, limits: engineLimits,
            tabs: edges.services.catalog, session: { session.stopCause() }
        )
        let control = EngineControl(host: host, session: session, wait: edges.waitForEnd, endProcess: edges.endProcess)

        // Not through the overlay, which needs the main thread. It takes this as a stop from elsewhere.
        let watch = MainThreadWatch(wait: edges.waitForEnd) { _ = control.beginStop(for: .notResponding) }

        let decisions = Decisions()
        let menu = AppMenu(
            features: features, canAct: !drivers.backends.isEmpty, browser: drivers.browser,
            text: edges.text, quit: quit
        )
        let overlay = edges.makeOverlay(
            control, OverlayWindows(listings: listings), engineLimits, serverLimits.promptTimeout, AppPart(
                problem: { menu.problem },
                command: Bundle.main.bundleURL.appending(path: "Contents/Helpers/SeatRelay").path(percentEncoded: false),
                pageClosed: edges.firstStart.end, takeBack: { decisions.takeBack($0) },
                pausedApps: { (drivers.eventMemory?.pauses ?? []).map { PausedApp($0) } },
                allowAgain: { drivers.eventMemory?.allowAgain($0.identifier) }, items: { menu.items() }
            )
        )
        menu.onChange = { [weak overlay] in overlay?.refresh() }
        prompts.connect(to: overlay.prompts)

        let keeper = LeaseKeeper(
            host: host, catalog: edges.services.catalog, listings: listings, denyList: denyList,
            // The menu names no window that is gone.
            windowClosed: { Task { @MainActor in overlay.refresh() } }, windowVacated: drivers.windowVacated
        )

        server = (try? edges.peers.get()).map { peers in
            SeatServer(
                engine: host.engine, denyList: denyList,
                windows: AgentWindows(listings: listings, keeper: keeper, hides: edges.hides),
                observer: Observer(drivers: drivers, capture: edges.capture, host: host), peers: peers, prompt: prompts,
                clock: edges.clock, awakeClock: edges.awakeClock, limits: serverLimits,
                connectionsChanged: { watch.agents(areConnected: $0 > 0) }
            )
        }
        if let server { decisions.follow(server, on: overlay) }
        (self.edges, self.host, self.control, self.overlay) = (edges, host, control, overlay)
        (self.menu, self.keeper, self.session, self.watch) = (menu, keeper, session, watch)
        if features.isOn(.mouseSeize) { overlay.permissions.setSecondMouseEnabled(true) }
    }

    /// Agents can connect only after everything that protects the person runs.
    func start() async {
        guard !control.isEnding else { return }
        sessionObserver = edges.session.observe({ [weak self] in self?.sessionEnds($0) }, { [weak self] in self?.personIsBack() })
        edges.startServices(edges.services)
        edges.startOverlay(overlay)
        watch.start()
        keeper.start()
        if let cause = session.stopCause() { await overlay.stopAll(for: cause).value }
        guard let server else {
            if case .failure(let refusal) = edges.peers { menu.connections = .refused(refusal) }
            return
        }
        do throws(EndpointError) {
            try await edges.startServer(server, edges.endpoint)
            menu.connections = .open
        } catch {
            menu.connections = .failed(error)
        }
    }

    /// Until the person closed the start page for the first time. The system can ask for a restart of the app while
    /// permissions are given, and the page comes back after it.
    var isFirstStart: Bool { edges.firstStart.isNow() }

    func openPage() { edges.openPage(overlay) }

    /// Every stop goes through the overlay, which keeps stops and resumes in order.
    func stopAll() { overlay.stopAll() }

    /// Leases stay, but nobody acts until the person resumes, however long ago the Mac woke up or the screen
    /// was unlocked. When this returns the Mac may sleep, so held input has to be released by then: it would
    /// stay down until the Mac wakes up.
    private func sessionEnds(_ cause: StopCause) {
        overlay.stopAll(for: cause)
        guard cause == .macSlept else { return }
        control.waitForRelease()
    }

    /// The system tells of it more than once, also when the Mac woke up and the screen is still locked.
    @discardableResult
    func personIsBack() -> Task<Void, Never>? {
        overlay.renewStopShortcut()
        return session.isOpen ? overlay.offerToResume() : nil
    }

    /// For the end of the app. The engine stops first, while the overlay still shows it; then every
    /// agent is told its receipts and its input is released; only then does the overlay go.
    func shutDown() async {
        control.beginEnd()
        let stopping = stopping ?? Task {
            await overlay.stopAll().value
            await server?.stop()
            keeper.stop()
            overlay.shutDown()
            watch.end()
            // Nothing acts in it any more. If it does not answer, it stays open and is found at the next start.
            await edges.drivers.browser?.close()
        }
        self.stopping = stopping
        await stopping.value
    }
}
