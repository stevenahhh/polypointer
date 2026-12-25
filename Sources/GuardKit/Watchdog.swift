import CoreGraphics
import Darwin
import Foundation
import Security

/// The program `FocusWatchdog`: a child of the app that lets go of what the app holds down when the app dies
/// or hangs.
public enum Watchdog {
    /// Returns the exit status.
    public static func run() -> Int32 {
        // A signal to the group of the app must not end it before the app, and the pipe tells the rest.
        for name in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { signal(name, SIG_IGN) }
        guard TrustedParent.isRunning() else { return 77 }
        // Before the app is gone, because the permission to post belongs to the app that started this.
        guard CGPreflightPostEventAccess() else { return 78 }
        WatchdogLoop.run(input: STDIN_FILENO, output: STDOUT_FILENO, hands: SystemReleasingHands())
        return 0
    }
}

/// Whether the parent of this process is an app of the team that signed it. Otherwise any program could start
/// it. What the parent was before an `exec` cannot be learned.
enum TrustedParent {
    static let identifiers = ["local.polypointer.app", "local.polypointer.probe-driver"]

    static func isRunning() -> Bool {
        guard let team = ownTeam(), let requirement = requirement(team: team) else { return false }
        // The kernel gives a process a new parent when its parent exits. So with the same identifier before
        // and after, the signature is the parent's and not that of a process that reused the identifier.
        let parent = getppid()
        var code: SecCode?
        guard parent > 1,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: parent] as CFDictionary, [], &code) == errSecSuccess,
              let code, satisfies(code, requirement)
        else { return false }
        return getppid() == parent
    }

    /// Nil when the team could be read as requirement language instead of as a name.
    static func requirement(team: String) -> String? {
        guard !team.isEmpty, team.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) }) else { return nil }
        let names = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and (\(names))"
    }

    private static func ownTeam() -> String? {
        var own: SecCode?, file: SecStaticCode?, information: CFDictionary?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own, SecCodeCheckValidity(own, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(own, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess
        else { return nil }
        return (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private static func satisfies(_ code: SecCode, _ requirement: String) -> Bool {
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess, let compiled else { return false }
        return SecCodeCheckValidity(code, [], compiled) == errSecSuccess
    }
}
