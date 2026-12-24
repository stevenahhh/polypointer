import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var composition: Composition?
    private var signals: [any DispatchSourceSignal] = []
    private var isStopped = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let composition = try Composition(.live(), quit: { NSApp.terminate(nil) })
            self.composition = composition
            signals = Self.signals(stopAll: { composition.stopAll() }, quit: { NSApp.terminate(nil) })
            Task { await composition.start() }
        } catch {
            FileHandle.standardError.write(Data("Polypointer: the list of protected apps cannot be read\n".utf8))
            exit(70)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let composition, !isStopped else { return .terminateNow }
        Task {
            await composition.shutDown()
            isStopped = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// SIGUSR1 is the test hook for "stop all". Like SIGTERM it can only end what agents do, which
    /// every program of the same user can do anyway.
    static func signals(
        stopAll: @escaping @MainActor () -> Void, quit: @escaping @MainActor () -> Void
    ) -> [any DispatchSourceSignal] {
        [(SIGUSR1, stopAll), (SIGTERM, quit)].map { number, action in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated(action) }
            source.activate()
            return source
        }
    }
}
