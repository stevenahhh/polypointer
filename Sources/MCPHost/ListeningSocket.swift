import Darwin
import Dispatch
import Foundation
import Synchronization

public enum EndpointError: Error, Hashable, Sendable {
    /// The directory is a symbolic link, belongs to another user or is open to others.
    case unsafeDirectory
    /// Another host holds this socket.
    case hostAlreadyRunning
    case pathTooLong
    case system(call: String, code: Int32)
}

/// Where the host listens. The relay looks in the same standard place.
public struct SocketEndpoint: Hashable, Sendable {
    public let path: String

    public init(path: String) { self.path = path }

    public static let standard = SocketEndpoint(
        path: NSHomeDirectory() + "/Library/Application Support/Polypointer/run/relay.sock"
    )

    var directory: String { (path as NSString).deletingLastPathComponent }
}

/// A listening Unix socket in a private directory. A lock file beside it, held for the life of
/// this object and dropped by the kernel after a crash, makes this the only host, so a socket
/// already there is a leftover and is replaced.
final class ListeningSocket: Sendable {
    private struct Open {
        let source: any DispatchSourceRead
        let lock: Int32
    }

    private let path: String
    private let state: Mutex<Open?>

    /// `accepted` receives each new descriptor and owns it.
    init(_ endpoint: SocketEndpoint, accepted: @escaping @Sendable (Int32) -> Void) throws(EndpointError) {
        path = endpoint.path
        try Self.preparePrivateDirectory(endpoint.directory)
        let lock = open(endpoint.directory + "/host.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw .system(call: "open", code: errno) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            Darwin.close(lock)
            throw code == EWOULDBLOCK ? .hostAlreadyRunning : .system(call: "flock", code: code)
        }
        let listener: Int32
        do throws(EndpointError) {
            listener = try Self.listen(at: endpoint.path)
        } catch {
            Darwin.close(lock)
            throw error
        }
        let queue = DispatchQueue(label: "local.polypointer.mcp.accept")
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        source.setEventHandler { [weak source] in
            while true {
                let connection = accept(listener, nil, nil)
                if connection >= 0 {
                    accepted(connection)
                } else if errno == EINTR || errno == ECONNABORTED {
                    continue
                } else {
                    // Without a free descriptor the socket stays readable: wait instead of spinning.
                    if errno != EWOULDBLOCK, let source {
                        source.suspend()
                        queue.asyncAfter(deadline: .now() + 1) { source.resume() }
                    }
                    return
                }
            }
        }
        source.setCancelHandler { Darwin.close(listener) }
        state = Mutex(Open(source: source, lock: lock))
        source.activate()
    }

    /// Removes the socket before it gives up the lock, so it never removes a successor's socket.
    func close() {
        let open = state.withLock { state in
            defer { state = nil }
            return state
        }
        guard let open else { return }
        unlink(path)
        open.source.cancel()
        // A child process that is just being started shares the lock until its `exec`, so closing
        // this descriptor alone could leave the lock held for a moment.
        flock(open.lock, LOCK_UN)
        Darwin.close(open.lock)
    }

    deinit { close() }

    private static func preparePrivateDirectory(_ directory: String) throws(EndpointError) {
        let parent = (directory as NSString).deletingLastPathComponent
        // A failure here shows up as the failure of `mkdir`.
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        guard mkdir(directory, 0o700) == 0 || errno == EEXIST else { throw .system(call: "mkdir", code: errno) }
        var status = stat()
        guard lstat(directory, &status) == 0 else { throw .system(call: "lstat", code: errno) }
        guard isPrivateDirectory(status, user: geteuid()) else { throw .unsafeDirectory }
    }

    static func isPrivateDirectory(_ status: stat, user: uid_t) -> Bool {
        status.st_mode & S_IFMT == S_IFDIR && status.st_uid == user && status.st_mode & 0o777 == 0o700
    }

    /// Binds under a temporary name and renames once it listens, so a client that sees the socket
    /// can connect to it, and a leftover is replaced in one step.
    private static func listen(at path: String) throws(EndpointError) -> Int32 {
        let staged = path + ".new"
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard staged.utf8.count < capacity else { throw .pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: staged.utf8) }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw .system(call: "socket", code: errno) }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        unlink(staged)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        for (call, succeeded) in [
            ("bind", { bound == 0 }),
            ("chmod", { chmod(staged, 0o600) == 0 }),
            ("listen", { Darwin.listen(descriptor, SOMAXCONN) == 0 }),
            ("rename", { rename(staged, path) == 0 }),
        ] as [(String, () -> Bool)] where !succeeded() {
            let code = errno
            Darwin.close(descriptor)
            unlink(staged)
            throw .system(call: call, code: code)
        }
        return descriptor
    }
}
