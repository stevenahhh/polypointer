import Darwin
import Foundation
import Synchronization
import SystemKit

/// This program again, as a child process that gets its grants. The file at the path of this program can be
/// exchanged while it runs, so the child starts suspended and goes on only when its running code is the same
/// as that of this process.
///
/// Limit: every process of the user can send SIGCONT, so an exchanged file could run for the moment until it
/// is killed here.
public final class OwnChild: Sendable {
    public enum Refusal: String, Error, Hashable, Sendable {
        case notStarted, otherProgram
    }

    public let pid: pid_t
    private let isReaped = Mutex(false)

    private init(pid: pid_t) { self.pid = pid }

    /// The child sees only `input`, `output`, the error output of this process and the fixed environment.
    /// `onExit` runs on a queue of its own.
    public static func start(
        _ arguments: [String], input: Int32, output: Int32, onExit: @escaping @Sendable () -> Void = {}
    ) throws(Refusal) -> OwnChild {
        guard let path = Bundle.main.executableURL?.path else { throw .notStarted }
        return try start(path, arguments, input: input, output: output, isExpected: OwnParent.isOwnProgram, onExit: onExit)
    }

    static func start(
        _ path: String, _ arguments: [String], input: Int32, output: Int32, isExpected: (PeerToken) -> Bool,
        onExit: @escaping @Sendable () -> Void = {}
    ) throws(Refusal) -> OwnChild {
        guard let pid = spawnSuspended(path, arguments, input, output) else { throw .notStarted }
        let child = OwnChild(pid: pid)
        child.watch(onExit)
        guard let token = PeerToken(process: pid), isExpected(token) else {
            child.forceEnd()
            throw .otherProgram
        }
        guard ProcessSignal.send(SIGCONT, to: .ownChild(pid)) else {
            child.forceEnd()
            throw .notStarted
        }
        return child
    }

    public func forceEnd() {
        isReaped.withLock { if !$0 { ProcessSignal.send(SIGKILL, to: .ownChild(pid)) } }
    }

    private func watch(_ onExit: @escaping @Sendable () -> Void) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .userInitiated))
        source.setEventHandler { [self] in
            source.cancel()
            isReaped.withLock {
                var status: Int32 = 0
                waitpid(pid, &status, 0)
                $0 = true
            }
            onExit()
        }
        source.resume()
    }

    private static func spawnSuspended(_ path: String, _ arguments: [String], _ input: Int32, _ output: Int32) -> pid_t? {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, input, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO)
        posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO)
        // Signals that this process ignores would stay ignored in the child.
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        let flags = POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        var words = ([path] + arguments).map { strdup($0) } + [nil]
        var variables = ChildProcess.environment.map { strdup("\($0)=\($1)") } + [nil]
        defer { (words + variables).forEach { free($0) } }
        var pid: pid_t = 0
        return posix_spawn(&pid, path, &actions, &attributes, &words, &variables) == 0 ? pid : nil
    }
}
