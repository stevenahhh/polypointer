import AppKit
import GuardKit
import MCPHost
import SeatCore
import SeatEngine
import Synchronization
import SystemKit

/// What the guard does on the real system.
///   guard --round-trips N                 N actions that would borrow the focus (default 1000): the real engine
///                                         must refuse every one, and the key window of ProbeTarget never
///                                         changes. The text of the actions is a marker; afterwards the
///                                         unified log and the temporary files must not contain it
///   guard --kill-host-during hold --times N   N times (default 100) a child holds the left button down in
///                                         ProbeTarget and is killed: the watchdog of the installed
///                                         Polypointer.app must let go within 1 s
/// Both need `gui-run --log-dir DIR`. The second one also writes down whether the hardware state shows a button
/// that a program holds: `personHolds` relies on that it does not.
enum Guard {
    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        if arguments == [holdArgument] { return await hold() }
        func number(_ flag: String, or standard: Int) -> Int? {
            guard let place = arguments.firstIndex(of: flag) else { return standard }
            return arguments.dropFirst(place + 1).first.flatMap(Int.init).flatMap { (1...10_000).contains($0) ? $0 : nil }
        }
        let isKill = arguments.first == "--kill-host-during" && arguments.dropFirst().first == "hold"
        guard isKill || arguments.isEmpty || arguments.first == "--round-trips",
              let count = isKill ? number("--times", or: 100) : number("--round-trips", or: 1000)
        else { return ExitCode.usage }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }
        let tag = UInt64.random(in: 1...UInt64.max)
        guard let log = GateLog(gate: "guard", settings: ["case": isKill ? "kill" : "refusals"], planned: isKill ? count : 1)
        else { return ExitCode.failure }
        guard await HumanSentinel.guardRun(tag: tag) != nil else { return ExitCode.notRun }
        let session: TargetSession
        do { session = try await TargetSession.launch(tag: tag, log: log) } catch {
            Run.say("\(error)")
            return ExitCode.failure
        }
        return isKill ? await killed(count, tag: tag, session, log) : await refused(count, session, log)
    }

    // MARK: Refusals

    @MainActor
    private static func refused(_ count: Int, _ session: TargetSession, _ log: GateLog) async -> Int32 {
        let clock = SystemEngineClock()
        let services = SystemServices(clock: clock)
        services.start()
        guard let numbers = await session.request(["cmd": "state"])?.fields["windowNumbers"] as? [String: Int],
              let a = numbers["A"], let b = numbers["B"]
        else {
            Run.say("ProbeTarget named no windows")
            return ExitCode.failure
        }
        let (used, leased) = (WindowRef(pid: session.pid, windowID: UInt32(a)), WindowRef(pid: session.pid, windowID: UInt32(b)))
        let limit = clock.now + .seconds(5)
        while services.focus.trail(since: nil).current != .window(used), clock.now < limit {
            try? await clock.sleep(until: clock.now + .milliseconds(50))
        }
        guard services.focus.trail(since: nil).current == .window(used) else {
            Run.say("window A of ProbeTarget is not seen as the key window")
            return ExitCode.failure
        }

        let marker = "guard-marker-" + UUID().uuidString
        let backend = Borrower()
        guard let denyList = try? LeaseDenyList.bundled() else { return ExitCode.failure }
        let host = SeatHost(
            backends: [backend], humanFocus: services.focus, denyList: denyList, clock: clock, classifier: SafeRisk(),
            guardPolicy: HumanGuardPolicy()
        )
        guard let seat = try? await host.engine.openSeat(),
              (try? await host.engine.lease(
                LeaseCandidate(window: leased, bundleIdentifier: "local.polypointer.probe-target"), for: seat)) != nil
        else {
            Run.say("no seat for window B")
            return ExitCode.failure
        }
        let trial = log.start(sub: "refusals", preconditions: [:])
        let mark = session.mark
        var refusals = 0
        for _ in 0..<count {
            let receipt = await host.engine.perform(.typeText(marker), seat: seat)
            if receipt.outcome == .refused(.wouldDivertHumanInput) { refusals += 1 }
        }
        _ = await host.engine.closeSeat(seat)
        let state = await session.request(["cmd": "state"])
        let keyChanges = session.events(since: mark).filter { $0.kind == "key" || $0.kind == "active" }.count
        let found = await occurrences(of: marker)
        let metrics: [String: Double] = [
            "refusals": Double(refusals), "performed": Double(backend.performed), "keyChanges": Double(keyChanges),
            "markers": Double(found ?? 0),
        ]
        let passes = refusals == count && backend.performed == 0 && keyChanges == 0 && found == 0 && state?.string("key") == "A"
        if !passes { trial.fail(metrics) }
        trial.end(pass: passes, metrics: metrics, notMeasured: found == nil ? ["scan": "the unified log could not be read"] : [:])
        log.finish()
        Run.say("guard: \(refusals)/\(count) refused, \(keyChanges) changes of the key window, marker found \(found.map(String.init) ?? "not scanned")")
        return passes ? ExitCode.ok : ExitCode.failure
    }

    /// Lines of the unified log and temporary files that contain the marker. Nil when the log cannot be read.
    private static func occurrences(of marker: String) async -> Int? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let show = Process(), output = Pipe()
                show.executableURL = URL(filePath: "/usr/bin/log")
                // Without the marker, because the arguments of a process are visible.
                show.arguments = ["show", "--last", "10m", "--style", "compact", "--info", "--debug", "--predicate", "eventMessage CONTAINS \"guard-marker-\""]
                show.standardOutput = output
                show.standardError = FileHandle.nullDevice
                DispatchQueue.global().asyncAfter(deadline: .now() + 60) { if show.isRunning { show.terminate() } }
                guard (try? show.run()) != nil, let text = try? output.fileHandleForReading.readToEnd() ?? Data() else {
                    return continuation.resume(returning: nil)
                }
                show.waitUntilExit()
                guard show.terminationStatus == 0 else { return continuation.resume(returning: nil) }
                let needle = Data(marker.utf8)
                var found = text.split(separator: 0x0A).count { $0.range(of: needle) != nil }
                let places = [Run.runDirectory, ProcessInfo.processInfo.environment["POLY_LOG_DIR"], NSTemporaryDirectory()]
                for place in places.compactMap({ $0 }) {
                    let files = FileManager.default.enumerator(
                        at: URL(filePath: place), includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
                    for case let file as URL in files ?? FileManager.DirectoryEnumerator() {
                        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        guard values?.isRegularFile == true, values?.fileSize ?? .max < 10_000_000 else { continue }
                        if (try? Data(contentsOf: file))?.range(of: needle) != nil { found += 1 }
                    }
                }
                continuation.resume(returning: found)
            }
        }
    }

    /// Offers what only a borrowed focus could do.
    private final class Borrower: InputBackend {
        let kind = BackendKind.processEvents
        private let count = Atomic(0)
        var performed: Int { count.load(ordering: .relaxed) }

        func offer(_ intent: Intent, context: OfferContext) -> Offer? { Offer(disturbances: [.keyWindow]) }
        func releaseAll(seat: SeatID) async {}

        func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
            count.add(1, ordering: .relaxed)
            throw .notDispatched(.unsupported)
        }
    }

    private struct SafeRisk: RiskClassifier {
        func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment { RiskAssessment(level: .safe) }
    }

    // MARK: A host that is killed while it holds a button

    private static let holdArgument = "--hold-button"

    private struct Order: Codable {
        let x: Double, y: Double
        let tag: Int64
    }

    /// What the child says once the button is down.
    private struct Held: Codable {
        let answerMilliseconds: Double
        let hardwareShowsIt: Bool
    }

    @MainActor
    private static func killed(_ count: Int, tag: UInt64, _ session: TargetSession, _ log: GateLog) async -> Int32 {
        guard let area = await session.canvas() else {
            Run.say("ProbeTarget has no canvas")
            return ExitCode.failure
        }
        let start = CGEvent(source: nil)?.location
        defer { if let start { OverlayPoster.warp(to: start) } }
        let order = Order(x: area.midX, y: area.midY, tag: Int64(bitPattern: tag))
        var passed = 0
        for _ in 0..<count {
            let trial = log.start(sub: "kill", preconditions: [:])
            let mark = session.mark
            guard let (child, held) = await startChild(order, log) else {
                trial.fail([:])
                trial.end(pass: false, metrics: [:], notMeasured: ["release": "the child held nothing; is Polypointer.app installed?"])
                break
            }
            let down = await session.waitFor(from: mark, timeout: 2) { isTagged($0, "leftMouseDown") }
            let killedAt = ProcessInfo.processInfo.systemUptime
            kill(child, SIGKILL)
            let up = await session.waitFor(from: mark, timeout: 2) { isTagged($0, "leftMouseUp") }
            let took = ProcessInfo.processInfo.systemUptime - killedAt
            let staysDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
            let ups = session.events(since: mark).filter { isTagged($0, "leftMouseUp") }.count
            let metrics: [String: Double] = [
                "releaseMs": took * 1000, "ups": Double(ups), "staysDown": staysDown ? 1 : 0,
                "answerMs": held.answerMilliseconds, "hardwareShowsIt": held.hardwareShowsIt ? 1 : 0,
            ]
            let passes = down != nil && up != nil && took <= 1 && ups == 1 && !staysDown && !held.hardwareShowsIt
            if !passes { trial.fail(metrics) }
            trial.end(pass: passes, metrics: metrics)
            if staysDown { post(.leftMouseUp, order) }
            guard passes else { break }
            passed += 1
        }
        log.finish()
        Run.say("guard: the button was let go after \(passed)/\(count) kills")
        return passed == count ? ExitCode.ok : ExitCode.failure
    }

    @MainActor
    private static func isTagged(_ event: ProbeEvent, _ type: String) -> Bool {
        event.kind == "event" && event.string("at") == "app" && event.string("type") == type && event.bool("tagged") == true
    }

    /// With the hands of the harness, which do not depend on what is tested.
    private static func post(_ type: CGEventType, _ order: Order) {
        let event = CGEvent(
            mouseEventSource: CGEventSource(stateID: .privateState), mouseType: type,
            mouseCursorPosition: CGPoint(x: order.x, y: order.y), mouseButton: .left)
        event?.setIntegerValueField(.eventSourceUserData, value: order.tag)
        event?.post(tap: .cgSessionEventTap)
    }

    /// The child obeys only a parent that runs this build and made its socket.
    @MainActor
    private static func startChild(_ order: Order, _ log: GateLog) async -> (pid: pid_t, held: Held)? {
        var ends: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { return nil }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        let own = FileHandle(fileDescriptor: ends[0], closeOnDealloc: true)
        let child = try? OwnChild.start(["guard", holdArgument], input: ends[1], output: ends[1])
        close(ends[1])
        guard let child, let data = try? JSONEncoder().encode(order) else { return nil }
        log.process(child.pid, role: .app)
        let line: Data? = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                guard OwnParent.give(data, over: own.fileDescriptor) else { return continuation.resume(returning: nil) }
                var limit = timeval(tv_sec: 10, tv_usec: 0)
                setsockopt(own.fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
                var bytes = [UInt8](repeating: 0, count: 1024)
                let count = read(own.fileDescriptor, &bytes, bytes.count)
                continuation.resume(returning: count > 0 ? Data(bytes[..<count]) : nil)
            }
        }
        guard let held = line.flatMap({ try? JSONDecoder().decode(Held.self, from: $0) }) else {
            kill(child.pid, SIGKILL)
            return nil
        }
        return (child.pid, held)
    }

    /// The child: holds the left button down until it is killed, or for 5 s.
    @MainActor
    private static func hold() async -> Int32 {
        guard let (data, _) = try? OwnParent.order(over: STDIN_FILENO), let order = try? JSONDecoder().decode(Order.self, from: data)
        else { return ExitCode.usage }
        let clock = SystemEngineClock()
        let program = URL(filePath: NSHomeDirectory()).appending(path: "Applications/Polypointer.app/Contents/Helpers/FocusWatchdog")
        guard let link = try? WatchdogLink.start(program, tag: order.tag, clock: clock) else { return ExitCode.failure }
        let limit = clock.now + .seconds(3)
        while !link.isAvailable, clock.now < limit { try? await clock.sleep(until: clock.now + .milliseconds(10)) }
        let asked = clock.now
        let button = HeldInput.button(0)
        guard let id = await link.willHold(button, in: .session, for: .seconds(6)) else { return ExitCode.failure }
        let answered = clock.now.sinceOrigin - asked.sinceOrigin
        post(.leftMouseDown, order)
        try? await clock.sleep(until: clock.now + .milliseconds(50))
        let held = Held(answerMilliseconds: answered / .milliseconds(1), hardwareShowsIt: SystemPersonInput().holds(button))
        if let line = try? JSONEncoder().encode(held) { FileHandle.standardOutput.write(line) }
        try? await clock.sleep(until: clock.now + .seconds(5))
        post(.leftMouseUp, order)
        link.didRelease(id)
        return ExitCode.failure
    }
}
