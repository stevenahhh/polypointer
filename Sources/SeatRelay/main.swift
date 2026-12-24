// Copies bytes between an MCP client's stdio and the Polypointer app's socket. Standard output
// carries only what the app sends; everything the relay itself says goes to standard error.
//
//   SeatRelay                  connects to the app that contains it, starting it if needed
//   SeatRelay --socket <path>  connects to this socket and never starts an app (tests)

import AppKit
import SeatCore
import Synchronization

struct RelayFailure: Error {
    let message: String
}

enum Relay {
    static let launchTimeout = DispatchTimeInterval.seconds(15)
    /// How long the app may take to close the seat after the client ended its input.
    static let closeTimeout = DispatchTimeInterval.seconds(15)
    static let clientEnded = Atomic<Bool>(false)

    static func run(_ arguments: [String]) throws -> Never {
        // Either side can leave at any time; a write must then fail instead of ending the relay.
        var ignore = sigaction()
        ignore.__sigaction_u.__sa_handler = SIG_IGN
        guard sigaction(SIGPIPE, &ignore, nil) == 0 else { throw RelayFailure(message: "cannot ignore SIGPIPE") }
        let socket: Int32
        switch arguments.count {
        case 0:
            socket = try connectStartingApp(NSHomeDirectory() + "/" + RelaySocket.pathInHome)
        case 2 where arguments[0] == "--socket":
            guard let connected = try connect(to: arguments[1]) else {
                throw RelayFailure(message: "nothing listens on the given socket")
            }
            socket = connected
        default:
            throw RelayFailure(message: "usage: SeatRelay [--socket <path>]")
        }

        Thread.detachNewThread {
            if copy(from: STDIN_FILENO, to: socket) {
                clientEnded.store(true, ordering: .releasing)
                shutdown(socket, SHUT_WR)
                DispatchQueue.global().asyncAfter(deadline: .now() + closeTimeout) {
                    fail("the app did not close the connection in time")
                }
            }
            // A failed write means the app closed the socket; the other direction reports it.
        }
        guard copy(from: socket, to: STDOUT_FILENO) else { fail("the connection to the app or the client broke") }
        guard clientEnded.load(ordering: .acquiring) else { fail("the app closed the connection") }
        exit(0)
    }

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("SeatRelay: \(message)\n".utf8))
        exit(1)
    }

    /// Copies until the input ends. False when a read or a write failed.
    private static func copy(from input: Int32, to output: Int32) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(input, &buffer, buffer.count)
            if count == 0 { return true }
            if count < 0 {
                if errno == EINTR { continue }
                return false
            }
            var sent = 0
            while sent < count {
                let written = buffer.withUnsafeBytes { write(output, $0.baseAddress! + sent, count - sent) }
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += written
            }
        }
    }

    /// Nil when no host listens: no socket, or one left by a host that crashed.
    private static func connect(to path: String) throws -> Int32? {
        let directory = (path as NSString).deletingLastPathComponent
        var status = stat()
        guard lstat(directory, &status) == 0 else {
            if errno == ENOENT { return nil }
            throw RelayFailure(message: "cannot read the socket directory: \(String(cString: strerror(errno)))")
        }
        guard status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid(), status.st_mode & 0o777 == 0o700 else {
            throw RelayFailure(message: "the socket directory is not private to this user")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw RelayFailure(message: "the socket path is too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw RelayFailure(message: "cannot create a socket") }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            close(descriptor)
            throw RelayFailure(message: "cannot set up the socket")
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected == 0 { return descriptor }
        let code = errno
        close(descriptor)
        if code == ENOENT || code == ECONNREFUSED { return nil }
        throw RelayFailure(message: "cannot connect to the app: \(String(cString: strerror(code)))")
    }

    private static func connectStartingApp(_ path: String) throws -> Int32 {
        if let connected = try connect(to: path) { return connected }
        let app = try enclosingApp()

        // The host renames its socket into this directory once it listens. Watching starts before
        // the app does, so that change cannot be missed.
        let directory = (path as NSString).deletingLastPathComponent
        let parent = (directory as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        mkdir(directory, 0o700)
        let watched = open(directory, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard watched >= 0 else { throw RelayFailure(message: "cannot watch the socket directory") }
        let changed = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: watched, eventMask: .write, queue: .global()
        )
        source.setEventHandler { changed.signal() }
        source.setCancelHandler { close(watched) }
        source.activate()
        defer { source.cancel() }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { _, error in
            if error != nil { fail("the app could not be started") }
        }
        let deadline = DispatchTime.now() + launchTimeout
        while true {
            if let connected = try connect(to: path) { return connected }
            guard changed.wait(timeout: deadline) == .success else {
                throw RelayFailure(message: "the app did not start listening in time")
            }
        }
    }

    /// The relay lives at `Polypointer.app/Contents/Helpers/SeatRelay`.
    private static func enclosingApp() throws -> URL {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw RelayFailure(message: "cannot locate the relay")
        }
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard app.pathExtension == "app" else {
            throw RelayFailure(message: "the app is not running and this relay is not inside it")
        }
        return app
    }
}

do {
    try Relay.run(Array(CommandLine.arguments.dropFirst()))
} catch let failure as RelayFailure {
    Relay.fail(failure.message)
} catch {
    Relay.fail("cannot prepare the socket directory")
}
