import Foundation

enum ExitCode {
    static let ok: Int32 = 0
    static let failure: Int32 = 1
    static let usage: Int32 = 64
    static let notImplemented: Int32 = 70
    static let notRun: Int32 = 75
    static let missingGrant: Int32 = 77
}

/// Process lifecycle shared by every subcommand. When scripts/gui-run launches the app it
/// sets POLY_RUN_DIR (pid, target.pid and exit status files), POLY_RESTORE_PID (the app
/// to give the front back to) and POLY_RUNNER_PID (the runner; its exit aborts this run).
@MainActor
enum Run {
    static let runDirectory = ProcessInfo.processInfo.environment["POLY_RUN_DIR"].map(URL.init(fileURLWithPath:))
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

    static func writeRunFile(_ name: String, _ contents: String) {
        guard let runDirectory else { return }
        let final = runDirectory.appendingPathComponent(name)
        let staging = runDirectory.appendingPathComponent(".\(name).tmp")
        do {
            try Data("\(contents)\n".utf8).write(to: staging)
            _ = try FileManager.default.replaceItemAt(final, withItemAt: staging)
        } catch {
            say("cannot write run file \(name): \(error)")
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
}
