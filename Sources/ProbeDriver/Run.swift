import Darwin
import Foundation
import SystemKit

enum ExitCode {
    static let ok: Int32 = 0
    static let failure: Int32 = 1
    static let usage: Int32 = 64
    static let notImplemented: Int32 = 70
    static let notRun: Int32 = 75
    static let missingGrant: Int32 = 77
}

/// Process lifecycle shared by every subcommand. When scripts/gui-run launches the app it sets
/// POLY_RUN_DIR, POLY_RESTORE_PID (the app to give the front back to) and POLY_RUNNER_PID (the
/// runner; its exit aborts this run). Run files in POLY_RUN_DIR, the protocol with gui-run:
///   pid, target.pid   written by this process          exit       exit status
///   target-2.pid ...  further ProbeTargets of this run
///   sentinel          HumanSentinel is watching          heartbeat  sentinel heartbeat (mtime)
///   human             "<epoch> <cause> <reason>"         handoff    written by gui-run: go ahead
///   log               path of the gate log (GateLog)     clock      uptime when that log began
///   timeout           written by gui-run before it stops a run that took too long
///   attended          written by gui-run --attended: the owner takes part
///   browser-...       a test browser and its profile, which gui-run ends if this process could not
///   secure            ProbeTarget may have taken secure event input, so gui-run checks that it is off
@MainActor
enum Run {
    private nonisolated static let requestedDirectory = ProcessInfo.processInfo.environment["POLY_RUN_DIR"]
    nonisolated static let runDirectory = requestedDirectory.flatMap { isRunDirectory($0) ? $0 : nil }
    /// Input of the owner belongs to this run and does not end it. Every log says so, and no gate accepts it.
    nonisolated static let attended = runFileExists("attended")
    static let restorePid = ProcessInfo.processInfo.environment["POLY_RESTORE_PID"].flatMap { pid_t($0) }
    private nonisolated static let home = FileManager.default.homeDirectoryForCurrentUser.path
    private static var exitActions: [() -> Void] = []
    private static var sources: [any DispatchSourceProtocol] = []
    private static var finishing = false

    static func start() {
        signal(SIGPIPE, SIG_IGN)  // a runner that died must not cost us the cleanup
        // gui-run removes the directory when it ends, so this launch came too late, or gui-run did not make it.
        if requestedDirectory != nil && runDirectory == nil { finish(ExitCode.notRun) }
        writeRunFile("pid", "\(getpid())")
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    say("received signal \(sig); cleaning up")
                    GateLog.abortActive(runFileExists("timeout") ? .timeout : .signal)
                    finish(128 + sig)
                }
            }
            source.resume()
            sources.append(source)
        }
        if let runner = ProcessInfo.processInfo.environment["POLY_RUNNER_PID"].flatMap({ pid_t($0) }) {
            guard ProcessSignal.isRunning(runner) == true else { finish(ExitCode.notRun) }
            let source = DispatchSource.makeProcessSource(identifier: runner, eventMask: .exit, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    say("the runner exited; aborting")
                    GateLog.abortActive(.runnerGone)
                    finish(ExitCode.notRun)
                }
            }
            source.resume()
            sources.append(source)
            // It can have ended before the source watched it.
            if ProcessSignal.isRunning(runner) != true { finish(ExitCode.notRun) }
        }
    }

    static func atExit(_ action: @escaping () -> Void) {
        exitActions.append(action)
    }

    static func finish(_ code: Int32) -> Never {
        GateLog.abortActive(.driverStopped)  // no effect on a log that is closed
        if !finishing {
            finishing = true
            for action in exitActions.reversed() { action() }
        }
        writeRunFile("exit", "\(code)")
        exit(code)
    }

    /// Every program of the user can name a directory, and run files replace files of the same name. So only
    /// one like those that gui-run makes is accepted: its name, private to this user, and no link.
    nonisolated static func isRunDirectory(_ path: String) -> Bool {
        var info = stat()
        // With a slash at the end, lstat would look behind a link.
        return !path.hasSuffix("/") && URL(fileURLWithPath: path).lastPathComponent.hasPrefix("pp-run-") && lstat(path, &info) == 0
            && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid() && info.st_mode & 0o077 == 0
    }

    /// Writes a file that is not there yet. For every path that comes from outside: it opens no existing file
    /// and follows no link, so no other program can use it to overwrite a file of the person.
    nonisolated static func create(_ data: Data, at path: String) -> Bool {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return write(data, to: fd)
    }

    private nonisolated static func runFileExists(_ name: String) -> Bool {
        runDirectory.map { access("\($0)/\(name)", F_OK) == 0 } ?? false
    }

    /// Atomic and async-signal-tolerant (plain POSIX calls), so any thread may use it.
    nonisolated static func writeRunFile(_ name: String, _ contents: String) {
        guard let runDirectory else { return }
        let final = "\(runDirectory)/\(name)"
        let staging = "\(runDirectory)/.\(name).\(pthread_mach_thread_np(pthread_self())).tmp"
        unlink(staging)
        if !create(Data("\(contents)\n".utf8), at: staging) || rename(staging, final) != 0 {
            unlink(staging)
            say("cannot write run file \(name)")
        }
    }

    nonisolated static func removeRunFile(_ name: String) {
        if let runDirectory { unlink("\(runDirectory)/\(name)") }
    }

    /// Waits for gui-run to create a run file, watching the directory instead of polling.
    /// True at once without a run directory (a run that gui-run did not start).
    static func waitForRunFile(_ name: String, timeout: Double) async -> Bool {
        guard let runDirectory else { return true }
        let path = "\(runDirectory)/\(name)"
        let fd = open(runDirectory, O_EVTONLY)
        guard fd >= 0 else { return false }
        return await withCheckedContinuation { continuation in
            var resumed = false
            let watch = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
            let timer = DispatchSource.makeTimerSource(queue: .main)
            let settle: (Bool) -> Void = { found in
                guard !resumed else { return }
                resumed = true
                watch.cancel()
                timer.cancel()
                continuation.resume(returning: found)
            }
            watch.setEventHandler { if access(path, F_OK) == 0 { settle(true) } }
            watch.setCancelHandler { close(fd) }
            timer.setEventHandler { settle(access(path, F_OK) == 0) }
            timer.schedule(deadline: .now() + timeout)
            watch.resume()
            timer.resume()
            if access(path, F_OK) == 0 { settle(true) }
        }
    }

    /// Messages may end up in committed logs, so they never show the home directory.
    nonisolated static func say(_ message: String) {
        write(Data("ProbeDriver: \(message.replacingOccurrences(of: home, with: "~"))\n".utf8), to: STDERR_FILENO)
    }

    @discardableResult
    nonisolated static func write(_ object: [String: Any], to fd: Int32) -> Bool {
        write(try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) + Data([0x0A]), to: fd)
    }

    /// Plain writes: FileHandle raises an exception when the runner that reads the pipe is gone.
    @discardableResult
    private nonisolated static func write(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    static func notImplemented(_ name: String, todo: Int) -> Int32 {
        say("\(name) is not implemented yet (plan todo \(todo))")
        return ExitCode.notImplemented
    }

    /// Test hook: POLY_STALL_MAIN_MS blocks the main thread once, to prove the abort path does
    /// not depend on it. It can only make a run fail or abort.
    static func stallMainIfRequested() {
        guard let ms = ProcessInfo.processInfo.environment["POLY_STALL_MAIN_MS"].flatMap({ Int($0) }), ms > 0 else {
            return
        }
        say("stalling the main thread for \(ms) ms (POLY_STALL_MAIN_MS)")
        Thread.sleep(forTimeInterval: Double(ms) / 1000)
    }
}
