import AppKit
import Darwin
import SystemKit

struct ProbeEvent: @unchecked Sendable {
    let index: Int
    let fields: [String: Any]

    var kind: String { fields["ev"] as? String ?? "" }
    func string(_ key: String) -> String? { fields[key] as? String }
    func int(_ key: String) -> Int? { fields[key] as? Int }
    func bool(_ key: String) -> Bool? { fields[key] as? Bool }
}

enum ProbeError: Error, CustomStringConvertible {
    case targetMissing(String)
    case socket(String)
    case launch(String)
    case notReady
    case places(String)

    var description: String {
        switch self {
        case .targetMissing(let path): "ProbeTarget.app not found at \(path); run scripts/build-app"
        case .socket(let detail): "control socket: \(detail)"
        case .launch(let detail): "cannot launch ProbeTarget: \(detail)"
        case .notReady: "ProbeTarget did not report ready in time"
        case .places(let detail): "ProbeTarget's windows are not in place: \(detail)"
        }
    }
}

/// A running ProbeTarget and its event stream. Every line it sends is kept in `events`;
/// `waitFor` resolves on the first matching event at or after a mark, or nil on timeout or
/// target exit, without polling.
@MainActor
final class TargetSession {
    var pid: pid_t { process.pid }
    private let process: KnownProcess
    private(set) var events: [ProbeEvent] = []
    private(set) var exited = false
    private let log: GateLog
    private let socketPath: String
    private let listenFD: Int32
    private var connectionFD: Int32 = -1
    private var pending = Data()
    private var reader: (any DispatchSourceRead)?
    private var isPaused = false
    private var sources: [any DispatchSourceProtocol] = []
    private var waiters: [Waiter] = []
    private var nextRequestID = 1

    private final class Waiter {
        let from: Int
        let predicate: (ProbeEvent) -> Bool
        var continuation: CheckedContinuation<ProbeEvent?, Never>?
        var timer: DispatchSourceTimer?

        init(from: Int, predicate: @escaping (ProbeEvent) -> Bool) {
            self.from = from
            self.predicate = predicate
        }
    }

    static var targetURL: URL {
        Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("ProbeTarget.app")
    }

    /// In the run directory, which gui-run removes even when this process was killed.
    private static func controlPath(_ suffix: String) -> String {
        Run.runDirectory.map { $0 + "/control\(suffix).sock" } ?? NSTemporaryDirectory() + "pp-\(getpid())\(suffix).sock"
    }

    /// `number` tells several of one run apart. gui-run and scripts/agent-test end them all, by the files `target*.pid`.
    static func launch(
        tag: UInt64, log: GateLog, number: Int = 1, extraArguments: [String] = [], readyTimeout: Double = 15
    ) async throws -> TargetSession {
        let suffix = number == 1 ? "" : "-\(number)"
        let url = targetURL
        guard FileManager.default.fileExists(atPath: url.path) else { throw ProbeError.targetMissing(url.lastPathComponent) }
        let path = controlPath(suffix)
        let listenFD = try listen(at: path)
        let process: KnownProcess
        do {
            process = try await AppLaunch.open(
                url, as: AppLaunch.probeTarget, arguments: ["--control", path, "--tag", String(tag)] + extraArguments,
                activates: true)
        } catch {
            close(listenFD)
            unlink(path)
            throw ProbeError.launch("\(error)")
        }
        log.process(process.pid, role: .target)
        let session = TargetSession(process, log: log, socketPath: path, listenFD: listenFD)
        Run.writeRunFile("target\(suffix).pid", "\(session.pid)")
        Run.atExit { session.shutdown(restorePid: Run.restorePid) }
        guard let ready = await session.waitFor(from: 0, timeout: readyTimeout, { $0.kind == "ready" }) else {
            throw ProbeError.notReady
        }
        if let problem = ready.string("problem") { throw ProbeError.places(problem) }
        return session
    }

    private init(_ process: KnownProcess, log: GateLog, socketPath: String, listenFD: Int32) {
        self.process = process
        self.log = log
        self.socketPath = socketPath
        self.listenFD = listenFD
        let accept = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: .main)
        accept.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.acceptConnection() } }
        accept.resume()
        let exit = DispatchSource.makeProcessSource(identifier: process.pid, eventMask: .exit, queue: .main)
        exit.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.targetExited() } }
        exit.resume()
        sources = [accept, exit]
    }

    var mark: Int { events.count }

    func waitFor(from: Int, timeout: Double, _ predicate: @escaping (ProbeEvent) -> Bool) async -> ProbeEvent? {
        if let found = events[min(from, events.count)...].first(where: predicate) { return found }
        if exited { return nil }
        let waiter = Waiter(from: from, predicate: predicate)
        return await withCheckedContinuation { continuation in
            waiter.continuation = continuation
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.resolve(waiter, with: nil) }
            }
            timer.resume()
            waiter.timer = timer
            waiters.append(waiter)
        }
    }

    func request(_ command: [String: Any], timeout: Double = 3) async -> ProbeEvent? {
        let id = nextRequestID
        nextRequestID += 1
        var line = command
        line["id"] = id
        let from = mark
        guard send(line) else { return nil }
        return await waitFor(from: from, timeout: timeout) { $0.kind == "reply" && $0.int("id") == id }
    }

    func events(since mark: Int) -> ArraySlice<ProbeEvent> {
        events[min(mark, events.count)...]
    }

    /// Activations since `mark` by processes shown to be outside the harness. Pass them only to a
    /// sub-verdict that declares otherProcessActivation in Gates/thresholds.json; everywhere else an
    /// activation is an outcome.
    func interference(since mark: Int) -> [GateLog.Interference] {
        events(since: mark).filter { $0.kind == "otherActivation" }
            .compactMap { $0.int("pid").flatMap { log.outsideActivation(pid_t($0)) } }
    }

    /// Makes window A the key window and waits for that, at most two seconds. macOS may ignore an app that activates
    /// itself while the owner uses another one, so it is asked through accessibility too. `shutdown` gives the front back.
    func bringForward() async -> Bool {
        _ = await request(["cmd": "focus", "win": "A"])
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        return await OverlayStage.wait(2) { await self.request(["cmd": "state"])?.string("key") == "A" }
    }

    /// Asks the target to hand the front back and quit, then makes sure it is gone.
    /// Synchronous and bounded, so it is safe on every exit path.
    func shutdown(restorePid: pid_t?) {
        if !exited {
            var command: [String: Any] = ["cmd": "shutdown", "id": 0]
            if let restorePid { command["restorePid"] = Int(restorePid) }
            // A target that has not connected yet cannot be asked. Waiting for it would outlast the
            // sentinel's grace after an abort.
            if !send(command) || !Self.waitForExit(pid, seconds: 3) {
                Run.say("ProbeTarget did not quit; killing it")
                ProcessSignal.send(SIGKILL, to: .known(process))
                _ = Self.waitForExit(pid, seconds: 2)
            }
        }
        // A source that is released while it is suspended ends the process.
        resumeReading()
        reader = nil
        sources.forEach { $0.cancel() }
        sources.removeAll()
        if connectionFD >= 0 { close(connectionFD) }
        connectionFD = -1
        close(listenFD)
        unlink(socketPath)
    }

    private func send(_ object: [String: Any]) -> Bool {
        guard connectionFD >= 0, var data = try? JSONSerialization.data(withJSONObject: object) else { return false }
        data.append(0x0A)
        return data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(connectionFD, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }

    private func acceptConnection() {
        let fd = accept(listenFD, nil, nil)
        guard fd >= 0, connectionFD < 0 else {
            if fd >= 0 { close(fd) }
            return
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        connectionFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.readAvailable() } }
        source.resume()
        sources.append(source)
        reader = source
    }

    /// Lines of ProbeTarget wait until `resumeReading`, because each one wakes the main thread.
    func pauseReading() {
        guard !isPaused, let reader else { return }
        reader.suspend()
        isPaused = true
    }

    func resumeReading() {
        guard isPaused, let reader else { return }
        isPaused = false
        reader.resume()
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 16384)
        let n = read(connectionFD, &buffer, buffer.count)
        guard n > 0 else {
            if n == 0 || (errno != EINTR && errno != EAGAIN) { targetExited() }
            return
        }
        pending.append(contentsOf: buffer[0..<n])
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            pending.removeSubrange(pending.startIndex...newline)
            guard let fields = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
                Run.say("dropping a malformed line from ProbeTarget")
                continue
            }
            append(fields)
        }
    }

    private func append(_ fields: [String: Any]) {
        let event = ProbeEvent(index: events.count, fields: fields)
        events.append(event)
        for waiter in waiters where event.index >= waiter.from && waiter.predicate(event) {
            resolve(waiter, with: event)
        }
    }

    private func targetExited() {
        guard !exited else { return }
        exited = true
        append(["ev": "exited"])
        for waiter in waiters { resolve(waiter, with: nil) }
    }

    private func resolve(_ waiter: Waiter, with event: ProbeEvent?) {
        guard let continuation = waiter.continuation else { return }
        waiter.continuation = nil
        waiter.timer?.cancel()
        waiters.removeAll { $0 === waiter }
        continuation.resume(returning: event)
    }

    static func listen(at path: String) throws -> Int32 {
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ProbeError.socket("socket: \(String(cString: strerror(errno)))") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            throw ProbeError.socket("path too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 1) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw ProbeError.socket(message)
        }
        return fd
    }

    /// Blocks up to `seconds` for a process that is not our child to exit (kqueue NOTE_EXIT).
    static func waitForExit(_ pid: pid_t, seconds: Double) -> Bool {
        let kq = kqueue()
        defer { close(kq) }
        var change = kevent(
            ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: NOTE_EXIT, data: 0, udata: nil)
        var result = kevent()
        var timeout = timespec(tv_sec: Int(seconds), tv_nsec: Int((seconds - Double(Int(seconds))) * 1e9))
        let n = kevent(kq, &change, 1, &result, 1, &timeout)
        if n < 0 || (n > 0 && result.flags & UInt16(EV_ERROR) != 0) {
            return ProcessSignal.isRunning(pid) == false
        }
        return n > 0
    }
}
