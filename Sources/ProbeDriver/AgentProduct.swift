import CaptureDriver
import Darwin
import Dispatch
import MCPHost
import OverlayUI
import SeatCore
import SeatEngine
import SystemKit

/// The product as `Composition` puts it together in Polypointer.app, from the same modules and, through the links in
/// App, from the same files of the app. It differs in who answers, in what agents can reach and in where it listens.
@MainActor
final class AgentProduct {
    private let services: SystemServices
    private let session = Session(.live)
    private let control: EngineControl
    private let overlay: SeatOverlay
    private let keeper: LeaseKeeper
    private let server: SeatServer
    private var sessionObserver: AnyObject?

    init(fence: TestWindows, approver: AgentApprover, peers: any PeerVerifying) throws {
        let clock = SystemEngineClock(), engineLimits = EngineLimits(), serverLimits = SeatServerLimits()
        let services = SystemServices(clock: clock)
        let drivers = Drivers.included(services: services, clock: clock)
        let denyList = try LeaseDenyList.bundled()
        let listings = Listings(catalog: services.catalog)
        let host = SeatHost(
            backends: drivers.backends.map { FencedBackend(backend: $0, fence: fence) }, humanFocus: services.focus,
            denyList: denyList, clock: clock, classifier: TargetClassifier(drivers: drivers), gate: approver,
            guardPolicy: drivers.guardPolicy, limits: engineLimits, tabs: services.catalog,
            session: { [session] in session.stopCause() })
        let control = EngineControl(
            host: host, session: session, wait: { $0.wait(timeout: .now() + $1 / .seconds(1)) == .success },
            endProcess: { _exit(ExitCode.failure) })
        let overlay = SeatOverlay(
            control: control, directory: OverlayWindows(listings: listings), limits: engineLimits,
            promptTimeout: serverLimits.promptTimeout)
        let keeper = LeaseKeeper(
            host: host, catalog: services.catalog, listings: listings, denyList: denyList,
            windowClosed: { Task { @MainActor in overlay.refresh() } }, windowVacated: drivers.windowVacated)
        let observer = Observer(drivers: drivers, capture: WindowCapture(catalog: services.catalog, clock: clock), host: host)
        server = SeatServer(
            engine: host.engine, denyList: denyList,
            windows: FencedWindows(all: AgentWindows(listings: listings, keeper: keeper), fence: fence),
            observer: FencedObserver(observer: observer, fence: fence), peers: peers, prompt: approver, clock: clock,
            limits: serverLimits)
        (self.services, self.control, self.overlay, self.keeper) = (services, control, overlay, keeper)
    }

    func start(at endpoint: SocketEndpoint) async throws {
        sessionObserver = SessionEdge.live.observe { [overlay, control] cause in
            overlay.stopAll(for: cause)
            if cause == .macSlept { control.waitForRelease() }
        }
        services.start()
        overlay.start()
        keeper.start()
        if let cause = session.stopCause() { await overlay.stopAll(for: cause).value }
        try await server.start(at: endpoint)
    }

    /// The same way as "stop all" of the person.
    func stopAll() async { await overlay.stopAll().value }

    /// For every way this process ends: no event is allowed any more when it returns.
    func beginEnd() { control.beginEnd() }

    func shutDown() async {
        beginEnd()
        await stopAll()
        await server.stop()
        keeper.stop()
        overlay.shutDown()
    }
}
