import Darwin
import Foundation
import Security

/// The kernel's audit token of the process at the other end of a socket. It names one process
/// image: a reused process identifier or an `exec` gives a different token.
public struct PeerToken: Hashable, Sendable {
    let words: [UInt32]

    init?(socket: Int32) {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
            size == socklen_t(MemoryLayout<audit_token_t>.size)
        else { return nil }
        words = withUnsafeBytes(of: token) { Array($0.bindMemory(to: UInt32.self)) }
    }

    /// The process identifier, the sixth word of a token (`audit_token_to_pid` in libbsm).
    var pid: pid_t { pid_t(bitPattern: words[5]) }

    var data: Data { words.withUnsafeBytes { Data($0) } }

    /// Whether the process image this token names still runs.
    var isAlive: Bool {
        var token = audit_token_t()
        withUnsafeMutableBytes(of: &token) { $0.copyBytes(from: data) }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return proc_pidpath_audittoken(&token, &path, UInt32(path.count)) > 0
    }
}

public enum PeerRefusal: Error, Hashable, Sendable {
    /// The peer is not the relay signed by this app's team.
    case notTheRelay
    /// The process that started the relay has exited, so nobody can say who it was.
    case launcherExited
    /// The process that started the relay has no valid signature to recognize it by.
    case launcherUnidentified
}

/// Decides whether a peer is the relay and which app started it.
public protocol PeerVerifying: Sendable {
    func launchingApp(of peer: PeerToken) async throws(PeerRefusal) -> LaunchingApp
}

public struct SignedRelayVerifier: PeerVerifying {
    public static let relayIdentifier = "local.polypointer.relay"

    private let relayRequirement: String

    /// `relayRequirement` is a code requirement in Apple's requirement language.
    init(relayRequirement: String) { self.relayRequirement = relayRequirement }

    /// Accepts only the relay signed by the team that signed the running app. Nil when the app has
    /// no team signature; the host must then not listen.
    public init?() {
        var host: SecCode?
        guard SecCodeCopySelf([], &host) == errSecSuccess, let host,
            let team = Self.signingInformation(of: host)?[kSecCodeInfoTeamIdentifier as String] as? String,
            !team.isEmpty, team.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) })
        else { return nil }
        self.init(relayRequirement: Self.relayRequirement(team: team))
    }

    static func relayRequirement(team: String) -> String {
        "identifier \"\(relayIdentifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }

    public func launchingApp(of peer: PeerToken) async throws(PeerRefusal) -> LaunchingApp {
        // Signature checks read files, so they stay off the cooperative thread pool.
        let result: Result<LaunchingApp, PeerRefusal> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { () throws(PeerRefusal) in try identify(peer) })
            }
        }
        return try result.get()
    }

    private func identify(_ peer: PeerToken) throws(PeerRefusal) -> LaunchingApp {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(relayRequirement as CFString, [], &requirement) == errSecSuccess,
            let requirement,
            let relay = Self.process([kSecGuestAttributeAudit: peer.data]),
            SecCodeCheckValidity(relay, [], requirement) == errSecSuccess
        else { throw .notTheRelay }

        return try Self.launcher(
            parent: { () throws(PeerRefusal) in try Self.liveParent(of: peer) },
            describe: { Self.process([kSecGuestAttributePid: $0]).flatMap(Self.describe) }
        )
    }

    /// The kernel gives a process a new parent when its parent exits. So if the relay has the same
    /// parent before and after the parent's signature was read, that identifier named the parent
    /// all along and was never reused.
    static func launcher(
        parent: () throws(PeerRefusal) -> pid_t, describe: (pid_t) -> LaunchingApp?
    ) throws(PeerRefusal) -> LaunchingApp {
        let before = try parent()
        let app = describe(before)
        guard try parent() == before else { throw .launcherExited }
        guard let app else { throw .launcherUnidentified }
        return app
    }

    private static func liveParent(of peer: PeerToken) throws(PeerRefusal) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let read = proc_pidinfo(peer.pid, PROC_PIDTBSDINFO, 0, &info, size)
        // Checked after the read: a live token means the identifier still belonged to the peer.
        guard peer.isAlive else { throw .notTheRelay }
        guard read == size, info.pbi_ppid > 1 else { throw .launcherExited }
        return pid_t(info.pbi_ppid)
    }

    private static func process(_ attributes: [CFString: Any]) -> SecCode? {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess else {
            return nil
        }
        return code
    }

    private static func describe(_ code: SecCode) -> LaunchingApp? {
        guard SecCodeCheckValidity(code, [], nil) == errSecSuccess,
            let info = signingInformation(of: code),
            let identifier = info[kSecCodeInfoIdentifier as String] as? String,
            let executable = info[kSecCodeInfoMainExecutable as String] as? URL,
            let rawRequirement = info[kSecCodeInfoDesignatedRequirement as String]
        else { return nil }
        // Security.framework documents this value as a SecRequirement.
        let requirement = rawRequirement as! SecRequirement
        var text: CFString?
        guard SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else { return nil }
        let properties = info[kSecCodeInfoPList as String] as? [String: Any]
        return LaunchingApp(
            name: properties?["CFBundleName"] as? String ?? executable.lastPathComponent,
            path: executable.path, signingIdentifier: identifier, designatedRequirement: text as String
        )
    }

    private static func signingInformation(of code: SecCode) -> [String: Any]? {
        var file: SecStaticCode?
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation)
        guard SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
            SecCodeCopySigningInformation(file, flags, &information) == errSecSuccess
        else { return nil }
        return information as? [String: Any]
    }
}
