import Darwin
import Foundation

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
///   sentinel          HumanSentinel is watching          heartbeat  sentinel heartbeat (mtime)
///   human             "<epoch> <reason>", run aborted    handoff    written by gui-run: go ahead
@MainActor
enum Run {
    nonisolated static let runDirectory = ProcessInfo.processInfo.environment["POLY_RUN_DIR"]
    static let restorePid = ProcessInfo.processInfo.environment["POLY_RESTORE_PID"].flatMap { pid_t($0) }
    private static var exitActions: [() -> Void] = []
    private static var sources: [any DispatchSourceProtocol] = []
    private static var finishing = false

    static func start() {
        writeRunFile("pid", "\(getpid())")
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    say("received signal \(sig); cleaning up")
                    finish(128 + sig)
                }
            }
            source.resume()
            sources.append(source)
        }
        if let runner = ProcessInfo.processInfo.environment["POLY_RUNNER_PID"].flatMap({ pid_t($0) }) {
            let source = DispatchSource.makeProcessSource(identifier: runner, eventMask: .exit, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    say("the runner exited; aborting")
                    finish(ExitCode.notRun)
                }
            }
            source.resume()
            sources.append(source)
            if kill(runner, 0) != 0 && errno == ESRCH { finish(ExitCode.notRun) }
        }
    }

    static func atExit(_ action: @escaping () -> Void) {
        exitActions.append(action)
    }

    static func finish(_ code: Int32) -> Never {
        if !finishing {
            finishing = true
            for action in exitActions.reversed() { action() }
        }
        writeRunFile("exit", "\(code)")
        exit(code)
    }

    /// Atomic and async-signal-tolerant (plain POSIX calls), so any thread may use it.
    nonisolated static func writeRunFile(_ name: String, _ contents: String) {
        guard let runDirectory else { return }
        let final = "\(runDirectory)/\(name)"
        let staging = "\(runDirectory)/.\(name).\(pthread_mach_thread_np(pthread_self())).tmp"
        let fd = open(staging, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return say("cannot write run file \(name)") }
        let bytes = Array("\(contents)\n".utf8)
        let written = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        close(fd)
        if written != bytes.count || rename(staging, final) != 0 {
            unlink(staging)
            say("cannot write run file \(name)")
        }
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

    nonisolated static func say(_ message: String) {
        FileHandle.standardError.write(Data("ProbeDriver: \(message)\n".utf8))
    }

    static func emit(_ object: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        FileHandle.standardOutput.write(data + Data([0x0A]))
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
