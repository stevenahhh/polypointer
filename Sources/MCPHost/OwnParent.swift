import Darwin
import Foundation
import Security

/// Lets a child process that uses a grant of its program obey only a parent that runs exactly the same
/// build. Arguments, environment and names prove nothing, because every program of the user can choose
/// them. The order comes over a socket that the parent made and the child inherited.
///
/// Limit, as in `SignedRelayVerifier`: a program that starts the child and then replaces itself with this
/// one (`exec`) looks like it, and can have a third process answer. macOS has no public way to learn what
/// a process was before.
public enum OwnParent {
    public enum Refusal: String, Error, Hashable, Sendable {
        case noParent
        /// The parent does not run this build.
        case otherProgram
        /// The parent does not hold the other end of the socket, or there is no socket.
        case otherEnd
        case noAnswer
    }

    private static let timeout = timeval(tv_sec: 3, tv_usec: 0)
    private static let nonceLength = 32

    /// For the child: the order, once its sender is proven. It blocks for a few seconds at most.
    public static func order(over socket: Int32) throws(Refusal) -> (order: Data, parent: PeerToken) {
        try order(
            parent: current, isOwnProgram: isOwnProgram, otherEnd: { PeerToken(socket: socket) }, ask: { ask(socket) })
    }

    /// For the parent: gives `order` to the child that asks at the other end. It blocks for a few seconds
    /// at most. False when nobody asked.
    public static func give(_ order: Data, over socket: Int32) -> Bool {
        limitWait(socket)
        guard let nonce = read(socket, until: { $0.count == nonceLength }) else { return false }
        return write(Data(hex(nonce).utf8) + order + Data([0x0A]), to: socket)
    }

    /// For a process that was opened as an app of its own and so has no parent to ask: the order from the other
    /// end of a socket that it was told to use, once that end is proven to run this build.
    public static func orderFromOtherEnd(of socket: Int32) throws(Refusal) -> Data {
        try order(
            parent: { PeerToken(socket: socket) }, isOwnProgram: isOwnProgram, otherEnd: { PeerToken(socket: socket) },
            ask: { ask(socket) }
        ).order
    }

    /// For whoever gives that order: whether the other end is this process and runs this build.
    public static func isOwnProgram(_ pid: pid_t, at socket: Int32) -> Bool {
        guard let peer = PeerToken(socket: socket), peer.pid == pid else { return false }
        return isOwnProgram(peer)
    }

    public static func isStill(_ parent: PeerToken) -> Bool { current() == parent }

    /// The parent is checked before it is asked, and must be the same process image afterwards.
    static func order(
        parent: () -> PeerToken?, isOwnProgram: (PeerToken) -> Bool, otherEnd: () -> PeerToken?, ask: () -> Data?
    ) throws(Refusal) -> (order: Data, parent: PeerToken) {
        guard let first = parent() else { throw .noParent }
        guard isOwnProgram(first) else { throw .otherProgram }
        guard otherEnd() == first else { throw .otherEnd }
        guard let order = ask() else { throw .noAnswer }
        guard otherEnd() == first else { throw .otherEnd }
        guard parent() == first else { throw .noParent }
        return (order, first)
    }

    private static func current() -> PeerToken? {
        try? SignedRelayVerifier.parent(
            identifier: { () throws(PeerRefusal) in
                let pid = getppid()
                guard pid > 1 else { throw .launcherExited }
                return pid
            }, token: PeerToken.init(process:))
    }

    /// Compares the running code of both, never a file.
    static func isOwnProgram(_ token: PeerToken) -> Bool {
        guard let hash = SignedRelayVerifier.ownInformation()?[kSecCodeInfoUnique as String] as? Data,
              let requirement = LaunchIdentity.program(hash: hex(hash)).requirement,
              let code = SignedRelayVerifier.process(token)
        else { return false }
        return SignedRelayVerifier.satisfies(code, requirement)
    }

    /// The random question makes sure that the answer was not written before the parent was checked.
    static func ask(_ socket: Int32) -> Data? {
        limitWait(socket)
        let nonce = Data((0..<nonceLength).map { _ in UInt8.random(in: .min ... .max) })
        guard write(nonce, to: socket), let line = read(socket, until: { $0.last == 0x0A }) else { return nil }
        let expected = Data(hex(nonce).utf8)
        return line.starts(with: expected) ? line.dropFirst(expected.count).dropLast() : nil
    }

    private static func limitWait(_ socket: Int32) {
        var limit = timeout
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// One byte at a time, so nothing behind the end is lost.
    private static func read(_ socket: Int32, until isWhole: (Data) -> Bool) -> Data? {
        var data = Data()
        var byte: UInt8 = 0
        while data.count < 1 << 16 {
            let n = Darwin.read(socket, &byte, 1)
            if n < 0 && errno == EINTR { continue }
            guard n == 1 else { return nil }
            data.append(byte)
            if isWhole(data) { return data }
        }
        return nil
    }

    private static func write(_ data: Data, to socket: Int32) -> Bool {
        data.withUnsafeBytes { Darwin.write(socket, $0.baseAddress, $0.count) } == data.count
    }

    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}
