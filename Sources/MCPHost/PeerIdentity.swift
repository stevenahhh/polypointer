import Darwin
import Foundation
import Security

/// The kernel's audit token of a process. It names one process image: a reused process identifier
/// or an `exec` gives a different token.
public struct PeerToken: Hashable, Sendable {
    let words: [UInt32]

    init(words: [UInt32]) { self.words = words }

    /// The process at the other end of a socket.
    init?(socket: Int32) {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
            size == socklen_t(MemoryLayout<audit_token_t>.size)
        else { return nil }
        self.init(token)
    }

    /// The process that has this identifier now. Nil when there is none or it is another user's.
    init?(process pid: pid_t) {
        let own = task_self_trap()
        defer { mach_port_deallocate(own, own) }
        var task = mach_port_name_t()
        guard task_name_for_pid(own, pid, &task) == KERN_SUCCESS else { return nil }
        defer { mach_port_deallocate(own, task) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(task, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        self.init(token)
    }

    private init(_ token: audit_token_t) {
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
    /// The process that started the relay has become another program (`exec`).
    case launcherChanged
    /// The process that started the relay has no valid signature to recognize it by.
    case launcherUnidentified
}

/// Decides whether a peer is the relay and which app is its parent.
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
            let requirement = LaunchIdentity.team(identifier: Self.relayIdentifier, team: team).requirement
        else { return nil }
        self.init(relayRequirement: requirement)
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
        guard let relay = Self.process(peer), Self.satisfies(relay, relayRequirement) else { throw .notTheRelay }
        return try Self.launcher(
            parent: { () throws(PeerRefusal) in
                try Self.parent(identifier: { () throws(PeerRefusal) in try Self.parentIdentifier(of: peer) }, token: PeerToken.init(process:))
            },
            describe: { Self.process($0).flatMap(Self.describe) }
        )
    }

    /// The parent must be the same process image before and after its signature was read.
    ///
    /// Limit: this sees what the parent is now. A program that starts the relay from a child and
    /// then replaces itself with an approved program (`exec`) before the check looks like that
    /// program. macOS offers no public way to learn what a process was before.
    static func launcher(
        parent: () throws(PeerRefusal) -> PeerToken, describe: (PeerToken) -> LaunchingApp?
    ) throws(PeerRefusal) -> LaunchingApp {
        let before = try parent()
        let app = describe(before)
        let after = try parent()
        guard after == before else { throw after.pid == before.pid ? .launcherChanged : .launcherExited }
        guard let app else { throw .launcherUnidentified }
        return app
    }

    /// The kernel gives a process a new parent when its parent exits. So if the identifier of the
    /// parent is the same before and after its token was read, the token is the parent's and not
    /// that of a process which reused the identifier.
    static func parent(
        identifier: () throws(PeerRefusal) -> pid_t, token: (pid_t) -> PeerToken?
    ) throws(PeerRefusal) -> PeerToken {
        let pid = try identifier()
        let token = token(pid)
        guard try identifier() == pid else { throw .launcherExited }
        guard let token else { throw .launcherUnidentified }
        return token
    }

    private static func parentIdentifier(of peer: PeerToken) throws(PeerRefusal) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let read = proc_pidinfo(peer.pid, PROC_PIDTBSDINFO, 0, &info, size)
        // Checked after the read: a live token means the identifier still belonged to the peer.
        guard peer.isAlive else { throw .notTheRelay }
        guard read == size, info.pbi_ppid > 1 else { throw .launcherExited }
        return pid_t(info.pbi_ppid)
    }

    private static func process(_ token: PeerToken) -> SecCode? {
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit: token.data] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess else { return nil }
        return code
    }

    /// Whether the running code has a valid signature that meets `requirement`.
    private static func satisfies(_ code: SecCode, _ requirement: String) -> Bool {
        var compiled: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess, let compiled else {
            return false
        }
        return SecCodeCheckValidity(code, [], compiled) == errSecSuccess
    }

    /// A signature is a claim: anyone can sign a program ad hoc with any identifier, team or
    /// designated requirement in it. So the claims only choose which identities to test, strongest
    /// first, and the running code gets the first one it really meets.
    private static func describe(_ code: SecCode) -> LaunchingApp? {
        guard let info = signingInformation(of: code),
            let executable = info[kSecCodeInfoMainExecutable as String] as? URL,
            let hash = info[kSecCodeInfoUnique as String] as? Data
        else { return nil }
        var claims = [LaunchIdentity.program(hash: hash.map { String(format: "%02x", $0) }.joined())]
        if let identifier = info[kSecCodeInfoIdentifier as String] as? String {
            if let team = info[kSecCodeInfoTeamIdentifier as String] as? String {
                claims.insert(.team(identifier: identifier, team: team), at: 0)
            }
            claims.insert(.apple(identifier: identifier), at: 0)
        }
        guard let identity = claims.first(where: { $0.requirement.map { satisfies(code, $0) } ?? false }) else { return nil }
        let properties = info[kSecCodeInfoPList as String] as? [String: Any]
        return LaunchingApp(
            claimedName: properties?["CFBundleName"] as? String ?? executable.lastPathComponent,
            path: executable.path, identity: identity
        )
    }

    private static func signingInformation(of code: SecCode) -> [String: Any]? {
        var file: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
            SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess
        else { return nil }
        return information as? [String: Any]
    }
}

extension LaunchIdentity {
    /// The code requirement that proves this identity. Nil when a part of it could be read as
    /// requirement language instead of as a name.
    var requirement: String? {
        func isName(_ text: String) -> Bool {
            !text.isEmpty && text.utf8.allSatisfy {
                switch $0 {
                case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                    UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"), UInt8(ascii: "_"):
                    true
                default: false
                }
            }
        }
        switch self {
        case .apple(let identifier):
            return isName(identifier) ? "identifier \"\(identifier)\" and anchor apple" : nil
        case .team(let identifier, let team):
            guard isName(identifier), isName(team) else { return nil }
            return "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        case .program(let hash):
            return isName(hash) ? "cdhash H\"\(hash)\"" : nil
        }
    }
}
