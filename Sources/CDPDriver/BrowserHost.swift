import Dispatch
import Foundation
import SeatCore
import Synchronization
import SystemKit

/// Starts the browser. The background-launch gate for the browser decides how, so that it does not take the front.
public protocol BrowserLaunching: Sendable {
    /// Starts a new instance of Google Chrome with exactly these arguments, without activating it, and returns
    /// its process.
    func launch(arguments: [String]) async throws -> Int32
}

public enum BrowserRequester: Hashable, Sendable {
    /// The person chose the menu step.
    case person
    case agent
}

public enum BrowserRefusal: Error, Hashable, Sendable {
    /// Starting the browser could take the front, so only the person may do it.
    case onlyThePersonMayLaunch(menuStep: String)
    /// There is no approved way to start it yet.
    case noLaunchMethod
    case launchFailed
    /// It started, but did not open its debugging port in time.
    case notReachable
    /// This Chrome did not ask the person, or the person did not agree.
    case noConsent
}

extension BrowserRefusal: CustomStringConvertible {
    public var description: String {
        switch self {
        case .onlyThePersonMayLaunch(let step):
            "The agent browser is not running, and only the person can start it: choose \"\(step)\" in the Polypointer menu."
        case .noLaunchMethod: "This version of Polypointer cannot start the agent browser."
        case .launchFailed: "Google Chrome could not be started."
        case .notReachable: "Google Chrome started but did not accept a connection."
        case .noConsent: "Google Chrome did not allow the connection."
        }
    }
}

/// Which browser features were measured as safe on this macOS build. Anything else is off.
struct BrowserVerdicts: Hashable, Sendable {
    var launch = Verdict.untested
    var coveredDrag = Verdict.untested
    var sameSiteFrame = Verdict.untested
    var crossOriginFrame = Verdict.untested
}

extension BrowserVerdicts {
    init(_ report: CapabilityReport) {
        let gate = report[.browserBackground]
        self.init(
            launch: gate.sub("launch"), coveredDrag: gate.sub("coveredDrag"),
            sameSiteFrame: gate.sub("sameSiteIframe"), crossOriginFrame: gate.sub("crossOriginIframe")
        )
    }
}

/// The browsers the driver may work in: one that this app owns and uses again as long as it runs,
/// and the person's own Chrome only after its consent dialog. It ends no process; closing asks the
/// browser itself.
public final class BrowserHost: Sendable {
    /// The menu item that starts the browser; refusals name it.
    public static let menuStep = "Open Agent Browser"
    /// The first Chrome that asks the person before a program may control the default profile.
    private static let firstVersionThatAsks = 144
    private static let launchTimeout = Duration.seconds(20)
    private static let connectTimeout = Duration.seconds(5)
    private static let consentTimeout = Duration.seconds(60)

    private struct State {
        var links: [Int32: BrowserLink] = [:]
        var exits: [Int32: any DispatchSourceProcess] = [:]
        var opening: Task<Result<Int32, BrowserRefusal>, Never>?
    }

    let clock: any EngineClock
    let verdicts: BrowserVerdicts
    let held: HeldInput
    private let profile: BrowserProfile
    private let launcher: (any BrowserLaunching)?
    private let opener: any CDPSocketOpening
    private let state = Mutex(State())

    /// `launcher` starts the browser as the background-launch gate measured it; without one nobody can start it.
    public convenience init(
        profile: BrowserProfile = .standard, capabilities: CapabilityReport, launcher: (any BrowserLaunching)?,
        clock: any EngineClock
    ) {
        self.init(
            profile: profile, verdicts: BrowserVerdicts(capabilities), launcher: launcher, opener: LoopbackSocketOpener(clock: clock), clock: clock
        )
    }

    init(
        profile: BrowserProfile, verdicts: BrowserVerdicts, launcher: (any BrowserLaunching)?,
        opener: any CDPSocketOpening, clock: any EngineClock
    ) {
        self.profile = profile
        self.verdicts = verdicts
        self.launcher = launcher
        self.opener = opener
        self.clock = clock
        held = HeldInput(clock: clock)
    }

    /// How the browser of this app is started: as the counted runs of the browser gate did it, whose verdicts
    /// hold for nothing else. The gate takes these lists from here and varies only the last two.
    static func arguments(profile directory: URL) -> [String] {
        baseArguments(profile: directory) + antiThrottlingSwitches + [noStartupWindow]
    }

    public static let antiThrottlingSwitches = [
        "--disable-background-timer-throttling", "--disable-backgrounding-occluded-windows", "--disable-renderer-backgrounding",
    ]
    /// Chrome shows its first window in front. So it starts without one, and `openFirstWindow` opens it behind.
    public static let noStartupWindow = "--no-startup-window"

    public static func baseArguments(profile directory: URL) -> [String] {
        [
            "--user-data-dir=\(directory.path(percentEncoded: false))", "--remote-debugging-port=0",
            "--no-first-run", "--no-default-browser-check",
            // Otherwise it asks for the keychain entry of the person's own Chrome, and that dialog would take
            // the keyboard. The price is that whoever can read the profile can read its cookies.
            "--use-mock-keychain",
        ]
    }

    func link(for pid: Int32) -> BrowserLink? { state.withLock { $0.links[pid] } }

    // MARK: The browser of this app

    /// The process of the running browser, started first if necessary, with at least one window. Requests that
    /// come together share one start.
    @discardableResult
    public func open(for requester: BrowserRequester) async throws(BrowserRefusal) -> Int32 {
        guard requester == .person || verdicts.launch == .go else {
            if let running = await running() { return running }
            throw .onlyThePersonMayLaunch(menuStep: Self.menuStep)
        }
        let opening = state.withLock { state in
            if let opening = state.opening { return opening }
            let opening = Task.detached { [self] in
                let result = await start()
                self.state.withLock { $0.opening = nil }
                return result
            }
            state.opening = opening
            return opening
        }
        return try await opening.value.get()
    }

    /// Also finds a browser that an earlier run of this app left open.
    private func running() async -> Int32? {
        if let own = state.withLock({ $0.links.values.first { !$0.isPersons } }) { return own.pid }
        guard let pid = profile.owner, let endpoint = BrowserEndpoint.read(profile: profile.directory) else { return nil }
        do {
            try await connect(pid: pid, endpoint: endpoint, isPersons: false, within: Self.connectTimeout)
            return pid
        } catch {
            return nil
        }
    }

    private func start() async -> Result<Int32, BrowserRefusal> {
        if let running = await running() { return await openFirstWindow(of: running) ? .success(running) : .failure(.notReachable) }
        guard let launcher else { return .failure(.noLaunchMethod) }
        let deadline = clock.now + Self.launchTimeout
        let changes: AsyncStream<Void>
        let pid: Int32
        do {
            try profile.create()
            try profile.turnOffPasswordSaving()
            try profile.removeOldEndpoint()
            changes = try profile.endpointChanges()
            pid = try await launcher.launch(arguments: Self.arguments(profile: profile.directory))
        } catch {
            return .failure(.launchFailed)
        }
        guard let endpoint = await firstEndpoint(after: changes, until: deadline) else { return .failure(.notReachable) }
        do {
            try await connect(pid: pid, endpoint: endpoint, isPersons: false, within: Self.connectTimeout)
        } catch {
            return .failure(.notReachable)
        }
        return await openFirstWindow(of: pid) ? .success(pid) : .failure(.notReachable)
    }

    /// Opens a window behind all others, by the steps that the gate measured. A browser that has a window, or
    /// goes on running after its last one was closed, is asked first.
    private func openFirstWindow(of pid: Int32) async -> Bool {
        let deadline = clock.now + Self.connectTimeout
        guard let control = try? await link(for: pid)?.control(until: deadline) else { return false }
        do {
            _ = try await control.call("Target.setDiscoverTargets", ["discover": true], until: deadline)
            let targets = try await control.call("Target.getTargets", until: deadline)["targetInfos"]?.array ?? []
            if targets.contains(where: { $0["type"] == "page" }) { return true }
            _ = try await control.call(
                "Target.createTarget", ["url": "about:blank", "newWindow": true, "background": true], until: deadline
            )
            return true
        } catch {
            return false
        }
    }

    private func firstEndpoint(after changes: AsyncStream<Void>, until deadline: Moment) async -> BrowserEndpoint? {
        let search = Task { [profile] () -> BrowserEndpoint? in
            for await _ in changes {
                if let endpoint = BrowserEndpoint.read(profile: profile.directory) { return endpoint }
            }
            return nil
        }
        let timer = Task { [clock] in
            guard (try? await clock.sleep(until: deadline)) != nil else { return }
            search.cancel()
        }
        defer { timer.cancel() }
        return await search.value
    }

    /// Asks the browser of this app to quit. The person's own Chrome is only disconnected.
    public func close() async {
        let links = state.withLock { state in
            defer {
                for exit in state.exits.values { exit.cancel() }
                state.exits = [:]
                state.links = [:]
            }
            return Array(state.links.values)
        }
        for link in links {
            if !link.isPersons, let control = try? await link.control(until: clock.now + Self.connectTimeout) {
                // The connection may end before the answer arrives; either way the request was made.
                _ = try? await control.call("Browser.close", until: clock.now + Self.connectTimeout)
            }
            end(link)
        }
    }

    // MARK: The person's own Chrome

    /// Connects to a Chrome the person already runs. Only for a step the person chose in the app,
    /// never for an agent. The person must have turned remote debugging on in Chrome; Chrome then
    /// asks for every connection, and each leased window needs one.
    public func attachToPersonsBrowser(
        pid: Int32, profile directory: URL = .applicationSupportDirectory.appending(path: "Google/Chrome")
    ) async throws(BrowserRefusal) {
        guard let endpoint = BrowserEndpoint.read(profile: directory) else { throw .noConsent }
        do {
            try await connect(pid: pid, endpoint: endpoint, isPersons: true, within: Self.consentTimeout)
        } catch {
            throw .noConsent
        }
    }

    func connect(
        pid: Int32, endpoint: BrowserEndpoint, isPersons: Bool, within timeout: Duration
    ) async throws(CDPFailure) {
        let link = BrowserLink(pid: pid, endpoint: endpoint, isPersons: isPersons, opener: opener, clock: clock)
        do throws(CDPFailure) {
            let control = try await link.control(until: clock.now + timeout)
            let answer = try await control.call("Browser.getVersion", until: clock.now + timeout)
            let version = answer["product"]?.string?.split(separator: "/").last?.split(separator: ".").first.flatMap { Int($0) }
            guard let version, !isPersons || version >= Self.firstVersionThatAsks else { throw .failed }
        } catch {
            link.disconnect()
            throw error
        }
        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit)
        exit.setEventHandler { [weak self] in self?.exited(pid) }
        keep(link)
        state.withLock { $0.exits.updateValue(exit, forKey: pid) }?.cancel()
        exit.activate()
    }

    func keep(_ link: BrowserLink) { state.withLock { $0.links.updateValue(link, forKey: link.pid) }?.disconnect() }

    func exited(_ pid: Int32) {
        let link = state.withLock { state in
            state.exits.removeValue(forKey: pid)?.cancel()
            return state.links.removeValue(forKey: pid)
        }
        if let link { end(link) }
    }

    private func end(_ link: BrowserLink) {
        link.disconnect()
        link.markExited()
        held.browserExited(link.pid)
    }
}
