import AppKit
import MCPHost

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

    static func open(
        _ app: URL, as identity: LaunchIdentity?, arguments: [String], activates: Bool
    ) async throws -> NSRunningApplication {
        try check(app, identity)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        configuration.environment = ChildProcess.environment
        configuration.activates = activates
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        return try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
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
