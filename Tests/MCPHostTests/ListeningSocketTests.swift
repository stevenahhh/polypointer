import Darwin
import Foundation
import Testing
@testable import MCPHost

@Suite struct ListeningSocketTests {
    @Test func aLeftoverSocketIsReplaced() async throws {
        let scratch = try Scratch()
        mkdir(scratch.path + "/run", 0o700)
        // A bound socket whose owner is gone: the file stays and refuses connections.
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: scratch.endpoint.path.utf8) }
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        close(stale)
        try #require(bound == 0)

        let accepted = Signal()
        let listener = try ListeningSocket(scratch.endpoint) { descriptor in
            close(descriptor)
            accepted.fire()
        }
        _ = try TestClient(path: scratch.endpoint.path)
        try await accepted.wait()
        listener.close()
        #expect(!FileManager.default.fileExists(atPath: scratch.endpoint.path))
    }

    @Test func aSecondHostIsRefusedAndTheFirstKeepsItsSocket() async throws {
        let host = try await Host()
        #expect(throws: EndpointError.hostAlreadyRunning) {
            _ = try ListeningSocket(host.scratch.endpoint) { close($0) }
        }
        _ = try await host.seated(FakeCatalog.first)
        try await host.stop()
        try ListeningSocket(host.scratch.endpoint) { close($0) }.close()
    }

    /// A process that is being started has a copy of every descriptor until its `exec`.
    @Test func aCopyOfTheLockDescriptorDoesNotKeepTheNextHostOut() throws {
        let scratch = try Scratch()
        let listener = try ListeningSocket(scratch.endpoint) { close($0) }
        var lock = stat()
        try #require(stat(scratch.path + "/run/host.lock", &lock) == 0)
        let held = (0..<getdtablesize()).first { descriptor in
            var status = stat()
            return fstat(descriptor, &status) == 0 && status.st_ino == lock.st_ino && status.st_dev == lock.st_dev
        }
        let copy = dup(try #require(held))
        defer { close(copy) }
        listener.close()
        try ListeningSocket(scratch.endpoint) { close($0) }.close()
    }

    @Test func onlyAPrivateDirectoryOfThisUserIsUsed() throws {
        let scratch = try Scratch()
        let run = scratch.path + "/run", real = scratch.path + "/real"
        mkdir(real, 0o700)
        symlink(real, run)
        #expect(throws: EndpointError.unsafeDirectory) { _ = try ListeningSocket(scratch.endpoint) { close($0) } }
        unlink(run)
        mkdir(run, 0o700)
        chmod(run, 0o750)
        #expect(throws: EndpointError.unsafeDirectory) { _ = try ListeningSocket(scratch.endpoint) { close($0) } }

        var status = stat()
        try #require(lstat(real, &status) == 0)
        #expect(ListeningSocket.isPrivateDirectory(status, user: geteuid()))
        #expect(!ListeningSocket.isPrivateDirectory(status, user: geteuid() + 1))
    }

    @Test func aPathThatDoesNotFitIsRefused() throws {
        let scratch = try Scratch()
        let endpoint = SocketEndpoint(path: scratch.path + "/run/" + String(repeating: "s", count: 104))
        #expect(throws: EndpointError.pathTooLong) { _ = try ListeningSocket(endpoint) { close($0) } }
    }
}
