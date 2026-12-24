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
        any SeatControl, any SeatDirectory, EngineLimits, Duration, @escaping @MainActor () -> [NSMenuItem]
    ) -> SeatOverlay

    var clock: any EngineClock
    var services: SystemServices
    var capture: WindowCapture
    /// Nil when the app has no team signature. Then nobody can connect.
    var peers: (any PeerVerifying)?
    var endpoint = SocketEndpoint.standard
    var capabilities = CapabilityReport.bundled()
    var environment = ProcessInfo.processInfo.environment
    var permissions = Permissions()
    var drivers = Drivers.included
    var text = AppText()
    var makeOverlay: MakeOverlay = { SeatOverlay(control: $0, directory: $1, limits: $2, promptTimeout: $3, appItems: $4) }
    var startServices: @MainActor (SystemServices) -> Void = { $0.start() }
    var startOverlay: @MainActor (SeatOverlay) -> Void = { $0.start() }
    var startServer: @Sendable (SeatServer, SocketEndpoint) async throws(EndpointError) -> Void = { server, endpoint throws(EndpointError) in
        try await server.start(at: endpoint)
    }
    /// The Mac goes to sleep only after the handler returned.
    var beforeSleep: @MainActor (@escaping @MainActor () -> Void) -> Void = { handler in
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated(handler)
        }
    }
    /// At once, since whatever would still run at an orderly exit may be what hangs.
    var endProcess: @Sendable () -> Void = { _exit(1) }

    static func live() -> AppEdges {
        let clock = SystemEngineClock()
        let services = SystemServices(clock: clock)
        return AppEdges(
            clock: clock, services: services, capture: WindowCapture(catalog: services.catalog, clock: clock),
            peers: SignedRelayVerifier()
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
    private let keeper: LeaseKeeper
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

        let host = SeatHost(
            backends: drivers.backends, humanFocus: edges.services.focus, denyList: denyList, clock: edges.clock,
            classifier: TargetClassifier(drivers: drivers), gate: prompts, guardPolicy: drivers.guardPolicy, limits: engineLimits
        )
        let control = EngineControl(host: host, clock: edges.clock, endProcess: edges.endProcess)

        let menu = AppMenu(
            features: features, permissions: edges.permissions, canAct: !drivers.backends.isEmpty, text: edges.text, quit: quit
        )
        let overlay = edges.makeOverlay(
            control, OverlayWindows(listings: listings), engineLimits, serverLimits.promptTimeout, { menu.items() }
        )
        prompts.connect(to: overlay.prompts)

        let keeper = LeaseKeeper(
            host: host, catalog: edges.services.catalog, listings: listings, denyList: denyList,
            // The end of stuck input has no event.
            windowClosed: { Task { @MainActor in overlay.refresh() } }
        )

        server = edges.peers.map { peers in
            SeatServer(
                engine: host.engine, denyList: denyList, windows: AgentWindows(listings: listings, keeper: keeper),
                observer: Observer(drivers: drivers, capture: edges.capture, host: host), peers: peers, prompt: prompts,
                clock: edges.clock, limits: serverLimits
            )
        }
        (self.edges, self.host, self.control, self.overlay, self.menu, self.keeper) = (edges, host, control, overlay, menu, keeper)
        // This is what makes the system ask for Input Monitoring.
        if features.isOn(.mouseSeize) { overlay.permissions.setSecondMouseEnabled(true) }
    }

    /// Agents can connect only after everything that protects the person runs.
    func start() async {
        guard !control.isEnding else { return }
        edges.beforeSleep { [weak self] in self?.willSleep() }
        edges.startServices(edges.services)
        edges.startOverlay(overlay)
        keeper.start()
        guard let server else {
            menu.connections = .notSigned
            return
        }
        do throws(EndpointError) {
            try await edges.startServer(server, edges.endpoint)
            menu.connections = .open
        } catch {
            menu.connections = .failed(error)
        }
    }

    /// Every stop goes through the overlay, which keeps stops and resumes in order.
    func stopAll() { overlay.stopAll() }

    /// Without this an action would go on after waking up, in a window that the person may use by then,
    /// or its button or key would stay down as long as the Mac sleeps. Leases stay; the person resumes.
    private func willSleep() {
        let released = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) { [control] in
            await control.stopAndRelease()
            released.signal()
        }
        // The engine gives a release 2 s.
        _ = released.wait(timeout: .now() + 3)
        overlay.stopAll()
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
        }
        self.stopping = stopping
        await stopping.value
    }
}
