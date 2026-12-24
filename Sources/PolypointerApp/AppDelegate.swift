import AppKit
import MCPHost

/// How AppKit ends the app. Tests replace it.
struct AppKitEnd {
    var terminate: @MainActor () -> Void = { NSApp.terminate(nil) }
    var reply: @MainActor (NSApplication) -> Void = { $0.reply(toApplicationShouldTerminate: true) }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var composition: Composition?
    private let makeEdges: @MainActor () -> AppEdges
    private let appKit: AppKitEnd
    private var signals: [any DispatchSourceSignal] = []
    private var isTerminating = false
    private var isShuttingDown = false
    private var isShutDown = false

    init(makeEdges: @escaping @MainActor () -> AppEdges = AppEdges.live, appKit: AppKitEnd = AppKitEnd()) {
        self.makeEdges = makeEdges
        self.appKit = appKit
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let composition = try Composition(makeEdges(), quit: { [weak self] in self?.quit() })
            self.composition = composition
            signals = Self.signals(stopAll: { composition.stopAll() }, quit: quitter(composition.control))
            Task {
                await composition.start()
                // Its stop would reach none of the agents, so the person must not take it for the real one.
                if composition.menu.connections == .failed(.hostAlreadyRunning) { quit() }
            }
        } catch {
            FileHandle.standardError.write(Data("Polypointer: the list of protected apps cannot be read\n".utf8))
            exit(70)
        }
    }

    /// Every way to quit comes through here, also a logout or a restart, which begin here.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let composition, !isShutDown else { return .terminateNow }
        composition.control.beginEnd()
        isTerminating = true
        if !isShuttingDown {
            isShuttingDown = true
            Task {
                await composition.shutDown()
                isShutDown = true
                appKit.reply(sender)
            }
        }
        return .terminateLater
    }

    func cancelSignals() {
        for signal in signals { signal.cancel() }
    }

    private func quit() {
        if let composition { quitter(composition.control)() }
    }

    /// Works on any thread. The engine stops without the main thread. `terminate` runs the run loop until
    /// the reply, so it is called from the run loop itself: inside a block of the main queue, or a task
    /// of the main actor, no other one would run, and the reply would never come.
    private func quitter(_ control: EngineControl) -> @Sendable () -> Void {
        { [weak self] in
            control.beginEnd()
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { self?.terminate() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    private func terminate() {
        guard !isTerminating else { return }
        isTerminating = true
        appKit.terminate()
    }

    /// SIGUSR1 is the test hook for "stop all". Like the signals that quit, it can only end what agents
    /// do, which every program of the same user can do anyway.
    static func signals(
        stopAll: @escaping @MainActor () -> Void, quit: @escaping @Sendable () -> Void
    ) -> [any DispatchSourceSignal] {
        let stop = source(SIGUSR1, on: .main) { MainActor.assumeIsolated(stopAll) }
        return [stop] + [SIGTERM, SIGINT, SIGHUP].map { source($0, on: .global(qos: .userInitiated), quit) }
    }

    private static func source(
        _ number: Int32, on queue: DispatchQueue, _ action: @escaping @Sendable () -> Void
    ) -> any DispatchSourceSignal {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
        source.setEventHandler(handler: action)
        source.activate()
        return source
    }
}
