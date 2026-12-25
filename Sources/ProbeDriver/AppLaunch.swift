import AppKit
import MCPHost
import SystemKit

/// The one place where ProbeDriver opens an app. macOS judges an app that it opens by its own grants, and
/// not by those of ProbeDriver. Child processes are made by `ChildProcess`.
@MainActor
enum AppLaunch {
    /// Google Chrome, signed by Google.
    static let chrome = LaunchIdentity.team(identifier: "com.google.Chrome", team: "EQHXZ8M8AV")
    static var probeTarget: LaunchIdentity? { AppSignature.ownTeam(identifier: "local.polypointer.probe-target") }
    static var probeDriver: LaunchIdentity? { AppSignature.ownTeam(identifier: "local.polypointer.probe-driver") }
    /// The copy that scripts/capture-without-grant signs.
    static var driverWithoutGrant: LaunchIdentity? {
        AppSignature.ownTeam(identifier: "local.polypointer.probe-driver.nogrant")
    }

    /// How long macOS may take to name the process of an app that it says it has opened.
    private static let namingTime = 5.0

    /// The process and not the app object, whose identifier is -1 while macOS names none. Fails then, and signals nobody.
    static func open(
        _ app: URL, as identity: LaunchIdentity?, arguments: [String], activates: Bool
    ) async throws -> KnownProcess {
        try check(app, identity)
        guard let program = Bundle(url: app)?.executablePath else { throw ProbeError.launch("\(app.lastPathComponent) has no program") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        configuration.environment = ChildProcess.environment
        configuration.activates = activates
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        let opened = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        guard let process = await named(within: namingTime, by: { opened.processIdentifier }, { KnownProcess($0, running: program) }) else {
            throw ProbeError.launch("macOS names no running process for \(app.lastPathComponent); nothing was signalled")
        }
        return process
    }

    /// The first identifier that names a running process. One that ended at once has none.
    static func named<Known>(
        within limit: Double, by identifier: @MainActor () -> pid_t, _ known: @MainActor (pid_t) -> Known?
    ) async -> Known? {
        var found: Known?
        _ = await OverlayStage.wait(limit) {
            found = known(identifier())
            return found != nil
        }
        return found
    }

    static func check(_ app: URL, _ identity: LaunchIdentity?) throws {
        guard let identity, AppSignature.matches(app, identity) else {
            throw ProbeError.launch("\(app.lastPathComponent) is not signed as expected")
        }
    }
}

extension SelfCheck {
    /// For a self-check that starts something.
    static func now() throws(Refusal) -> SelfCheck {
        try SelfCheck(holdsGrant: Grant.allCases.contains(where: \.isGranted))
    }
}
