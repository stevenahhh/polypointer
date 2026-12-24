import Darwin
import Foundation
import Security

/// What a program that holds grants may start itself. A child process gets the grants too, so whoever
/// chooses the program, or changes how it runs, would get them.
public enum ChildProgram: Sendable {
    /// This program again.
    case own
    case shell
    case open
    /// A path that the caller chose.
    case unchecked(String, SelfCheck)

    fileprivate var executable: URL? {
        switch self {
        case .own: Bundle.main.executableURL
        case .shell: URL(filePath: "/bin/sh")
        case .open: URL(filePath: "/usr/bin/open")
        case .unchecked(let path, _): path.hasPrefix("/") ? URL(filePath: path) : nil
        }
    }
}

/// Proves that this process has nothing that a program chosen by the caller could borrow.
public struct SelfCheck: Sendable {
    public enum Refusal: String, Error, Hashable, Sendable {
        case holdsGrant, inAppBundle
    }

    public init(holdsGrant: Bool, executable: URL? = Bundle.main.executableURL) throws(Refusal) {
        guard !holdsGrant else { throw .holdsGrant }
        let parts = executable?.resolvingSymlinksInPath().pathComponents ?? ["unknown.app"]
        guard !parts.contains(where: { $0.lowercased().hasSuffix(".app") }) else { throw .inAppBundle }
    }
}

/// The one place where child processes are made.
public enum ChildProcess {
    public struct NoExecutable: Error {}

    /// Everything that a child sees. Nothing comes from the environment of this process, which its caller
    /// chose: PATH, BASH_ENV or DYLD_INSERT_LIBRARIES would decide what really runs.
    public static let environment: [String: String] = {
        var fixed = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        if let user = getpwuid(getuid()) {
            fixed["HOME"] = String(cString: user.pointee.pw_dir)
            fixed["USER"] = String(cString: user.pointee.pw_name)
        }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count) > 0 {
            fixed["TMPDIR"] = path.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } }
        }
        return fixed
    }()

    /// Not started yet. The caller only connects input and output.
    public static func make(_ program: ChildProgram, _ arguments: [String]) throws(NoExecutable) -> Process {
        guard let executable = program.executable else { throw NoExecutable() }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(filePath: "/")
        return process
    }
}

/// Checks an app on disk before macOS is asked to open it.
public enum AppSignature {
    /// The code of the app itself must be valid. Its resources are not read, because that takes seconds.
    public static func matches(_ app: URL, _ identity: LaunchIdentity) -> Bool {
        var code: SecStaticCode?
        var compiled: SecRequirement?
        guard let requirement = identity.requirement,
              SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess, let compiled,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code
        else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), compiled) == errSecSuccess
    }

    /// An app that this program's team signed. Nil when this program has no team signature.
    public static func ownTeam(identifier: String) -> LaunchIdentity? {
        var own: SecCode?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              let team = SignedRelayVerifier.signingInformation(of: own)?[kSecCodeInfoTeamIdentifier as String] as? String
        else { return nil }
        return .team(identifier: identifier, team: team)
    }
}
