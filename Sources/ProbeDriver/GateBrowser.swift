import AppKit
import Darwin
import MCPHost
import SystemKit

/// Google Chrome with a temporary profile of its own, started by one of the methods under test.
///
/// It is closed with `Browser.close`. What happens when this process ends first says `Upkeep`.
@MainActor
final class GateBrowser {
    enum Method: String, CaseIterable {
        case workspace
        case openHidden = "open-g-j"
        case noStartupWindow = "no-startup-window"
        case restoreFront = "restore-front"
        case reuse
    }

    struct Page {
        let target: String
        let session: String
        /// The session of the frame in the page, if the browser runs that frame in a process of its own.
        let frameSession: String?
        let window: Int
    }

    static let antiThrottlingSwitches = [
        "--disable-background-timer-throttling", "--disable-backgrounding-occluded-windows", "--disable-renderer-backgrounding",
    ]
    private static let bundleIdentifier = "com.google.Chrome"

    let pid: pid_t
    let client: BrowserClient
    private let profile: URL
    private let upkeep: Upkeep
    private var known: Set<String> = []

    private init(pid: pid_t, client: BrowserClient, profile: URL, upkeep: Upkeep) {
        self.pid = pid
        self.client = client
        self.profile = profile
        self.upkeep = upkeep
    }

    /// Starts the browser and connects to it. `executable` replaces Chrome in the self-check.
    /// `declare` gets the process as soon as it is known.
    static func start(
        _ method: Method, url: String, antiThrottling: Bool, executable: String? = nil, declare: (pid_t) -> Void
    ) async throws -> GateBrowser {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let profile = directory.appending(path: "polypointer-browser-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: profile, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let upkeep = Upkeep(profile: profile)
        var arguments = [
            "--user-data-dir=\(profile.path)", "--remote-debugging-port=0", "--no-first-run", "--no-default-browser-check",
            // Otherwise it asks for the keychain entry of the Chrome of the person, which can bring up a dialog.
            "--use-mock-keychain",
        ]
        if antiThrottling { arguments += antiThrottlingSwitches }
        // Chrome gives each site its own process on a Mac; the headless shell does so only when told.
        if executable != nil { arguments.append("--site-per-process") }
        arguments.append(method == .noStartupWindow ? "--no-startup-window" : url)
        let port = profile.appending(path: "DevToolsActivePort")
        let written = FileChanges(of: port)
        let started = try await launch(method, arguments, executable: executable)
        if let started {
            upkeep.isKnown(started)
            declare(started.pid)
        }
        guard let endpoint = await written.first(timeout: 15, { endpoint(in: port) }), let browser = started ?? owner(of: profile)
        else { throw BrowserProbeError.noEndpoint }
        if started == nil {
            upkeep.isKnown(browser)
            declare(browser.pid)
        }
        let client = BrowserClient(endpoint: endpoint)
        try await client.call("Target.setDiscoverTargets", ["discover": true])
        if method == .noStartupWindow {
            try await client.call("Target.createTarget", ["url": url, "newWindow": true, "background": true])
        }
        return GateBrowser(pid: browser.pid, client: client, profile: profile, upkeep: upkeep)
    }

    /// The process, if the method tells it.
    private static func launch(_ method: Method, _ arguments: [String], executable: String?) async throws -> ProcessSignal.Expected? {
        if let executable {
            return .ownChild(try spawn(.unchecked(executable, SelfCheck.now()), arguments))
        }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            throw BrowserProbeError.launch("Google Chrome is not installed")
        }
        if method == .openHidden {
            do { try AppLaunch.check(app, AppLaunch.chrome) } catch { throw BrowserProbeError.launch("\(error)") }
            _ = try spawn(.open, ["-g", "-j", "-n", "-a", app.path, "--args"] + arguments)
            return nil
        }
        do {
            // The other methods must not take the front; this one takes it and gives it back.
            return .known(try await AppLaunch.open(
                app, as: AppLaunch.chrome, arguments: arguments, activates: method == .restoreFront))
        } catch let error as ProbeError {
            throw BrowserProbeError.launch("\(error)")
        } catch {
            throw BrowserProbeError.launch((error as NSError).domain + " \((error as NSError).code)")
        }
    }

    private static func spawn(_ program: ChildProgram, _ arguments: [String]) throws -> pid_t {
        let process = try ChildProcess.make(program, arguments)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process.processIdentifier
    }

    private static func endpoint(in file: URL) -> (port: UInt16, path: String)? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n")
        guard lines.count == 2, let port = UInt16(lines[0]), lines[1].hasPrefix("/devtools/browser/") else { return nil }
        return (port, String(lines[1]))
    }

    /// Chrome links SingletonLock to "<host>-<pid>" while it uses a profile.
    private static func owner(of profile: URL) -> ProcessSignal.Expected? {
        let link = profile.appending(path: "SingletonLock").path
        guard let pid = (try? FileManager.default.destinationOfSymbolicLink(atPath: link))?.split(separator: "-").last.flatMap({ pid_t($0) }),
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier),
              let program = Bundle(url: app)?.executablePath
        else { return nil }
        return KnownProcess(pid, running: program).map { .known($0) }
    }

    // MARK: Pages

    /// Waits until a page with `url` exists that it has not answered before, and until it has loaded.
    func page(_ url: String, timeout: Double) async throws -> Page {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        func left() -> Double { max(0.1, end - ProcessInfo.processInfo.systemUptime) }
        let found = await client.first(from: 0, timeout: left()) { [known] message in
            guard ["Target.targetCreated", "Target.targetInfoChanged"].contains(message.method),
                  let info = message.params["targetInfo"] as? [String: Any], let id = info["targetId"] as? String
            else { return false }
            return info["type"] as? String == "page" && info["url"] as? String == url && !known.contains(id)
        }
        guard let target = (found?.params["targetInfo"] as? [String: Any])?["targetId"] as? String else {
            throw BrowserProbeError.unanswered("the page did not appear")
        }
        known.insert(target)
        let attached = try await client.call("Target.attachToTarget", ["targetId": target, "flatten": true], timeout: left())
        guard let session = attached["sessionId"] as? String else { throw BrowserProbeError.unexpected("no session") }
        try await client.call(
            "Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": false, "flatten": true], session: session,
            timeout: left())
        while true {
            // While the page is still being opened, its first script world can go away under the question.
            if try await isLoaded(session, timeout: left()) { break }
            guard left() > 0.1 else { throw BrowserProbeError.unanswered("the page did not load") }
            _ = await client.first(from: client.mark, timeout: 0.05) { _ in false }
        }
        let window = try await client.call("Browser.getWindowForTarget", session: session, timeout: left())
        guard let number = window["windowId"] as? Int else { throw BrowserProbeError.unexpected("no window") }
        let frame = client.received { message in
            message.method == "Target.attachedToTarget" && message.session == session
                && (message.params["targetInfo"] as? [String: Any])?["type"] as? String == "iframe"
        }
        return Page(
            target: target, session: session, frameSession: frame?.params["sessionId"] as? String, window: number)
    }

    private func isLoaded(_ session: String, timeout: Double) async throws -> Bool {
        do {
            return try await client.evaluate("loaded", session: session, timeout: timeout) as? Bool == true
        } catch BrowserProbeError.refused {
            return false
        }
    }

    func openWindow(_ url: String) async throws {
        try await client.call("Target.createTarget", ["url": url, "newWindow": true, "background": true])
    }

    /// Whether the window has gone. The browser goes on running, also without any window.
    func closeWindow(_ page: Page) async -> Bool {
        let mark = client.mark
        client.send("Target.closeTarget", ["targetId": page.target])
        return await client.first(from: mark, timeout: 5) {
            $0.method == "Target.targetDestroyed" && $0.params["targetId"] as? String == page.target
        } != nil
    }

    func setWindow(_ page: Page, _ bounds: [String: Any]) async throws {
        try await client.call("Browser.setWindowBounds", ["windowId": page.window, "bounds": bounds])
    }

    func windowState(_ page: Page) async throws -> String? {
        let answer = try await client.call("Browser.getWindowForTarget", session: page.session)
        return (answer["bounds"] as? [String: Any])?["windowState"] as? String
    }

    // MARK: End

    /// Asks the browser to quit and deletes its profile. False when it did not quit in time; `Upkeep`
    /// then deals with it when this process ends.
    func close() async -> Bool {
        client.send("Browser.close")
        let hasExited = await ProcessExit.wait(pid, timeout: 10)
        client.disconnect()
        guard hasExited else { return false }
        for _ in 0..<20 {
            // Helper processes may write once more after the browser has gone, so the profile must stay away.
            try? FileManager.default.removeItem(at: profile)
            try? await Task.sleep(for: .milliseconds(100))
            if !FileManager.default.fileExists(atPath: profile.path) {
                upkeep.isClosed()
                return true
            }
        }
        return false
    }

    /// For the way out of this process: nothing here waits.
    func closeOnExit() { client.send("Browser.close") }
}

/// Ends a test browser that this process could not close, and deletes its profile. Under gui-run a note in the run
/// directory names both, and gui-run or its guardian does it, also after a crash. Without gui-run, as in the
/// self-check, this process does it on its way out. Only the process that was noted gets a signal; one that is not
/// known is left alone and named, because a browser left over does less harm than a wrong signal.
@MainActor
private final class Upkeep {
    private let profile: URL
    private let note = "browser-\(UUID().uuidString)"
    private var browser: ProcessSignal.Expected?
    private var isOver = false

    init(profile: URL) {
        self.profile = profile
        write(["profile": profile.path])
        if Run.runDirectory == nil { Run.atExit { self.end() } }
    }

    func isKnown(_ browser: ProcessSignal.Expected) {
        self.browser = browser
        guard case .known(let process) = browser else { return }
        write(["profile": profile.path, "pid": Int(process.pid), "start": Int(process.start.seconds), "program": process.executable])
    }

    func isClosed() {
        isOver = true
        Run.removeRunFile(note)
    }

    private func write(_ facts: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: facts, options: [.sortedKeys]) else { return }
        Run.writeRunFile(note, String(decoding: data, as: UTF8.self))
    }

    private func end() {
        guard !isOver else { return }
        var hasEnded = browser.map { TargetSession.waitForExit($0.pid, seconds: 2) } ?? false
        if let browser {
            for (signal, seconds) in [(SIGTERM, 5.0), (SIGKILL, 2.0)] where !hasEnded {
                guard ProcessSignal.send(signal, to: browser) else { break }
                hasEnded = TargetSession.waitForExit(browser.pid, seconds: seconds)
            }
        }
        guard hasEnded else {
            return Run.say("a test browser may still run and was left alone; its profile is \(profile.lastPathComponent)")
        }
        try? FileManager.default.removeItem(at: profile)
    }
}

/// Says when a file was created or written. Watches from its creation on.
@MainActor
private final class FileChanges {
    private let file: URL
    private var sources: [any DispatchSourceFileSystemObject] = []
    private var changed: (() -> Void)?

    init(of file: URL) {
        self.file = file
        watch(file.deletingLastPathComponent())
    }

    /// The first value that `read` gives, asked now and after every change; nil after `timeout`.
    func first<T>(timeout: Double, _ read: @escaping () -> T?) async -> T? {
        defer {
            sources.forEach { $0.cancel() }
            changed = nil
        }
        let end = ProcessInfo.processInfo.systemUptime + timeout
        while true {
            if let value = read() { return value }
            guard ProcessInfo.processInfo.systemUptime < end else { return nil }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                var isDone = false
                let settle = {
                    guard !isDone else { return }
                    isDone = true
                    continuation.resume()
                }
                changed = settle
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, end - ProcessInfo.processInfo.systemUptime)) {
                    MainActor.assumeIsolated(settle)
                }
            }
        }
    }

    /// The directory tells of a new file, only the file itself of its content.
    private func watch(_ url: URL) {
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .extend], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.sources.count == 1, FileManager.default.fileExists(atPath: self.file.path) { self.watch(self.file) }
                self.changed?()
            }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.activate()
        sources.append(source)
    }
}

enum ProcessExit {
    /// Whether the process, which need not be a child, ended within `timeout`.
    @MainActor
    static func wait(_ pid: pid_t, timeout: Double) async -> Bool {
        guard let isRunning = ProcessSignal.isRunning(pid) else { return false }
        guard isRunning else { return true }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        defer { source.cancel() }
        return await withCheckedContinuation { continuation in
            var isDone = false
            let settle = { (hasExited: Bool) in
                guard !isDone else { return }
                isDone = true
                continuation.resume(returning: hasExited)
            }
            source.setEventHandler { MainActor.assumeIsolated { settle(true) } }
            source.activate()
            if ProcessSignal.isRunning(pid) == false { return settle(true) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { MainActor.assumeIsolated { settle(false) } }
        }
    }
}
