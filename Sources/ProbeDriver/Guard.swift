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
///   guard --kill-host-during hold --times N   N times (default 1) a second ProbeDriver, opened as an app of its
///                                         own, holds the left button down in ProbeTarget and is killed: the
///                                         watchdog of the installed Polypointer.app must let go within 1 s.
///                                         Run it once by itself first; more only after that one passed. The
///                                         first failure ends it, and this process lets go in every ending
///                                         SWITCHED OFF, see `whyNoKill`: it exits with 77 and does nothing
///   guard --self-check                    the rules by which a kill passes; no screen
/// The first two need `gui-run --log-dir DIR`. The second one also writes down whether the hardware state shows a button
/// that a program holds: `personHolds` relies on that it does not.
enum Guard {
    /// On 2026-12-25 this case sent a signal to the identifier -1 and so ended every program of the person. It stays off
    /// until a new design of it was reviewed.
    private static let whyNoKill: String? = "guard --kill-host-during is switched off until its new design is reviewed; nothing was done"

    /// Why a call is refused before it does anything, for the case and for the holder that it would open.
    static func refusal(_ arguments: [String]) -> String? {
        [holdArgument, "--kill-host-during"].contains(arguments.first) ? whyNoKill : nil
    }

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        if arguments == ["--self-check"] { return await KillFacts.check() }
        if let refusal = refusal(arguments) {
            Run.say(refusal)
            return ExitCode.missingGrant
        }
        if arguments.count == 2, arguments[0] == holdArgument { return await hold(arguments[1]) }
        func number(_ flag: String, or standard: Int) -> Int? {
            guard let place = arguments.firstIndex(of: flag) else { return standard }
            return arguments.dropFirst(place + 1).first.flatMap(Int.init).flatMap { (1...10_000).contains($0) ? $0 : nil }
        }
        let isKill = arguments.first == "--kill-host-during" && arguments.dropFirst().first == "hold"
        guard isKill || arguments.isEmpty || arguments.first == "--round-trips",
              let count = isKill ? number("--times", or: 1) : number("--round-trips", or: 1000)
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
        guard await services.personIsIn(used) else {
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

    struct SafeRisk: RiskClassifier {
        func classify(_ intent: Intent, context: OfferContext) async -> RiskAssessment { RiskAssessment(level: .safe) }
    }

    // MARK: The installed Polypointer

    /// Names the builds and grants that a result depends on, and returns the build of the watchdog.
    @MainActor
    @discardableResult
    static func noteInstalled(_ log: GateLog) -> String {
        let watchdog = GateLog.build(of: watchdogProgram.path)
        // Which grants Polypointer has, no other program can ask.
        log.note("installed", detail: [
            "polypointer": Bundle(url: polypointer)?.executablePath.map(GateLog.build(of:)) ?? "unknown", "focusWatchdog": watchdog,
            "isSignedByThisTeam": AppSignature.ownTeam(identifier: "local.polypointer.app").map { AppSignature.matches(polypointer, $0) } ?? false,
            "probeDriverGrants": Dictionary(uniqueKeysWithValues: Grant.allCases.map { ($0.rawValue, $0.isGranted) }),
            "polypointerGrants": "not known here, note them by hand",
        ])
        return watchdog
    }

    /// Nil when it does not say within three seconds that it can let go.
    static func startWatchdog(tag: Int64, clock: SystemEngineClock) async -> WatchdogLink? {
        guard let link = try? WatchdogLink.start(watchdogProgram, tag: tag, clock: clock) else { return nil }
        let limit = clock.now + .seconds(3)
        while !link.isAvailable, clock.now < limit { try? await clock.sleep(until: clock.now + .milliseconds(10)) }
        return link.isAvailable ? link : nil
    }

    // MARK: A host that is killed while it holds a button

    private static let holdArgument = "--hold-button"
    private static let polypointer = URL(filePath: NSHomeDirectory()).appending(path: "Applications/Polypointer.app")
    private static let watchdogProgram = polypointer.appending(path: "Contents/Helpers/FocusWatchdog")

    private struct Order: Codable {
        let x: Double, y: Double
        let window: Int
        let owner: pid_t
        let tag: Int64

        /// Otherwise the press would go into a window of the person.
        @MainActor var isOnTop: Bool {
            let point = CGPoint(x: x, y: y)
            return OverlayPoster.frame(of: window, owner: owner)?.contains(point) == true && OverlayPoster.windowOnTop(at: point) == window
        }

        /// With the hands of the harness, which do not depend on what is tested.
        func post(_ type: CGEventType) {
            let event = CGEvent(
                mouseEventSource: CGEventSource(stateID: .privateState), mouseType: type, mouseCursorPosition: CGPoint(x: x, y: y),
                mouseButton: .left)
            event?.setIntegerValueField(.eventSourceUserData, value: tag)
            event?.post(tap: .cgSessionEventTap)
        }
    }

    /// What the holder says once the button is down.
    private struct Held: Codable {
        let answerMilliseconds: Double
        let hardwareShowsIt: Bool
    }

    /// Lets go of what a holder pressed, or may have pressed, whichever way this process ends.
    @MainActor
    private final class SafetyNet {
        private var order: Order?

        init() { Run.atExit { [self] in _ = release() } }

        func watch(_ order: Order) { self.order = order }
        func isDone() { order = nil }

        /// False when there was nothing to let go of.
        func release() -> Bool {
            guard let order else { return false }
            order.post(.leftMouseUp)
            self.order = nil
            return true
        }
    }

    @MainActor
    private static func killed(_ count: Int, tag: UInt64, _ session: TargetSession, _ log: GateLog) async -> Int32 {
        let state = await session.request(["cmd": "state"])
        guard let area = await session.canvas(), let window = (state?.fields["windowNumbers"] as? [String: Int])?["A"] else {
            Run.say("ProbeTarget has no canvas")
            return ExitCode.failure
        }
        let start = CGEvent(source: nil)?.location
        defer { if let start { OverlayPoster.warp(to: start) } }
        let order = Order(x: area.midX, y: area.midY, window: window, owner: session.pid, tag: Int64(bitPattern: tag))
        let net = SafetyNet()
        let watchdog = noteInstalled(log)
        var passed = 0
        for number in 0..<count {
            // The first one decides whether there are others.
            let sub = number == 0 ? "single" : "kill"
            var cameForward = false
            guard await comesOnTop(bringing: { cameForward = await session.bringForward() }, isOnTop: { order.isOnTop }) else {
                let cover = OverlayPoster.cover(at: CGPoint(x: order.x, y: order.y), of: area, target: session.pid)
                log.note("not on top", detail: whatIsAbove(cover, cameForward: cameForward))
                log.skip(sub: sub, preconditions: ["targetOnTop": false])
                Run.say("the window of ProbeTarget is not on top, so nothing was pressed; the log says what is above it")
                break
            }
            let trial = log.start(sub: sub, preconditions: ["targetOnTop": true])
            let facts = await killOne(order, session, net, watchdog, log)
            let missing = facts.missing
            if !missing.isEmpty { trial.fail(facts.metrics) }
            let counts = trial.end(
                pass: missing.isEmpty, metrics: facts.metrics,
                notMeasured: facts.releaseMs == nil ? ["releaseMs": "nothing was let go after the kill"] : [:],
                detail: ["releasedBy": facts.releasedBy, "missing": missing])
            guard missing.isEmpty, counts else {
                Run.say("guard: \(sub) NOT passed: \(missing.isEmpty ? "something else interfered" : missing.joined(separator: "; "))")
                break
            }
            if number == 0 { Run.say("guard: single passed") }
            passed += 1
        }
        log.finish()
        Run.say("guard: the watchdog let go after \(passed)/\(count) kills")
        return passed == count ? ExitCode.ok : ExitCode.failure
    }

    /// ProbeTarget is still on its way to the front when it says that it is ready. Whoever presses asks once more.
    @MainActor
    static func comesOnTop(
        within limit: Double = 1, bringing bring: @MainActor () async -> Void, isOnTop: @MainActor () -> Bool
    ) async -> Bool {
        await bring()
        return await OverlayStage.wait(limit) { isOnTop() }
    }

    /// For the log: the kind and the layer of what lies above, never a name or a title.
    static func whatIsAbove(_ cover: [String: Any], cameForward: Bool) -> [String: Any] {
        let isOfHarness = ["ProbeDriver", "ProbeTarget"].contains(cover["owner"] as? String)
        return cover.merging(["belongsToHarness": isOfHarness, "targetCameForward": cameForward]) { $1 }
    }

    @MainActor
    private static func killOne(
        _ order: Order, _ session: TargetSession, _ net: SafetyNet, _ watchdog: String, _ log: GateLog
    ) async -> KillFacts {
        let mark = session.mark
        func isUp(_ event: ProbeEvent) -> Bool { isTagged(event, "leftMouseUp") }
        net.watch(order)
        let holder = await openHolder(order, log)
        var killedAt: Double?
        if let holder, await session.waitFor(from: mark, timeout: 2, { isTagged($0, "leftMouseDown") }) != nil,
           // One that is let go early arrives here, and not after the kill.
           await session.waitFor(from: mark, timeout: 0.2, isUp) == nil
        {
            let now = ProcessInfo.processInfo.systemUptime
            if ProcessSignal.send(SIGKILL, to: .known(holder.process)) { killedAt = now }
            let first = await session.waitFor(from: mark, timeout: 1.5, isUp)
            // A second one would follow at once.
            if let first { _ = await session.waitFor(from: first.index + 1, timeout: 0.3, isUp) }
        } else if let holder {
            ProcessSignal.send(SIGTERM, to: .known(holder.process))
        }
        let clicks = session.events(since: mark).filter { isUp($0) || isTagged($0, "leftMouseDown") }.map {
            KillFacts.Click(isDown: !isUp($0), time: ($0.fields["t"] as? NSNumber)?.doubleValue ?? 0)
        }
        let staysDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        // The watchdog had its time.
        if killedAt != nil, clicks.contains(where: { !$0.isDown }), !staysDown { net.isDone() }
        return KillFacts(
            clicks: clicks, killedAt: killedAt, staysDown: staysDown, releasedByDriver: net.release(),
            hardwareShowsIt: holder?.held.hardwareShowsIt, answerMs: holder?.held.answerMilliseconds, watchdog: watchdog)
    }

    @MainActor
    private static func isTagged(_ event: ProbeEvent, _ type: String) -> Bool {
        event.kind == "event" && event.string("at") == "app" && event.string("type") == type && event.bool("tagged") == true
    }

    private struct Holder {
        let process: KnownProcess
        /// The holder lets go and ends when this closes.
        let socket: FileHandle
        let held: Held
    }

    /// Opened as an app of its own, so that macOS judges it and its watchdog as it judges Polypointer. A child of
    /// this process would keep the permission of this process after it is killed.
    @MainActor
    private static func openHolder(_ order: Order, _ log: GateLog) async -> Holder? {
        guard let path = Run.runDirectory.map({ $0 + "/hold.sock" }), let data = try? JSONEncoder().encode(order),
              let listening = try? TargetSession.listen(at: path)
        else { return nil }
        defer {
            close(listening)
            unlink(path)
        }
        let process: KnownProcess
        do {
            process = try await AppLaunch.open(
                Bundle.main.bundleURL, as: AppLaunch.probeDriver, arguments: ["guard", holdArgument, path], activates: false)
        } catch {
            Run.say("no holder: \(error)")
            return nil
        }
        let pid = process.pid
        log.process(pid, role: .app)
        let answer: (socket: FileHandle, line: Data)? = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                guard isReadable(listening), case let end = accept(listening, nil, nil), end >= 0 else {
                    return continuation.resume(returning: nil)
                }
                let socket = FileHandle(fileDescriptor: end, closeOnDealloc: true)
                var bytes = [UInt8](repeating: 0, count: 1024)
                guard OwnParent.isOwnProgram(pid, at: end), OwnParent.give(data, over: end), isReadable(end),
                      case let count = read(end, &bytes, bytes.count), count > 0
                else { return continuation.resume(returning: nil) }
                continuation.resume(returning: (socket, Data(bytes[..<count])))
            }
        }
        guard let answer, let held = try? JSONDecoder().decode(Held.self, from: answer.line) else {
            // Its socket is closed by now, and a holder without one lets go and ends by itself.
            Run.say("the holder did not prove itself or did not hold; nothing was signalled")
            return nil
        }
        return Holder(process: process, socket: answer.socket, held: held)
    }

    /// Within ten seconds.
    private static func isReadable(_ descriptor: Int32) -> Bool {
        var waiting = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return poll(&waiting, 1, 10_000) == 1
    }

    /// The holder: holds the left button down until it is killed, its driver is gone or 5 s are over. Every
    /// ending but a kill lets go.
    @MainActor
    private static func hold(_ path: String) async -> Int32 {
        guard let socket = connect(to: path), let data = try? OwnParent.orderFromOtherEnd(of: socket),
              let order = try? JSONDecoder().decode(Order.self, from: data)
        else { return ExitCode.usage }
        let clock = SystemEngineClock()
        guard let link = await startWatchdog(tag: order.tag, clock: clock) else { return ExitCode.failure }
        let asked = clock.now
        let button = HeldInput.button(0)
        guard let id = await link.willHold(button, in: .session, for: .seconds(6)) else { return ExitCode.failure }
        let answered = clock.now.sinceOrigin - asked.sinceOrigin
        Run.atExit {
            order.post(.leftMouseUp)
            link.didRelease(id)
        }
        let driver = DispatchSource.makeReadSource(fileDescriptor: socket, queue: .main)
        driver.setEventHandler { MainActor.assumeIsolated { Run.finish(ExitCode.notRun) } }
        driver.resume()
        guard order.isOnTop else { return ExitCode.notRun }
        order.post(.leftMouseDown)
        try? await clock.sleep(until: clock.now + .milliseconds(50))
        let held = Held(answerMilliseconds: answered / .milliseconds(1), hardwareShowsIt: SystemPersonInput().holds(button))
        if let line = try? JSONEncoder().encode(held) { _ = line.withUnsafeBytes { write(socket, $0.baseAddress, $0.count) } }
        try? await clock.sleep(until: clock.now + .seconds(5))
        driver.cancel()
        return ExitCode.failure
    }

    private static func connect(to path: String) -> Int32? {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0 ? descriptor : nil
    }
}

extension SystemServices {
    /// Waits up to five seconds until this is seen as the window of the person.
    func personIsIn(_ window: SeatCore.WindowRef) async -> Bool {
        let clock = SystemEngineClock(), limit = clock.now + .seconds(5)
        while focus.trail(since: nil).current != .window(window), clock.now < limit {
            try? await clock.sleep(until: clock.now + .milliseconds(50))
        }
        return focus.trail(since: nil).current == .window(window)
    }
}
