import AppKit
import HIDPointers

/// Can one mouse be taken from the system, so that it no longer moves the system cursor?
///   seize-gate                 the gate; the device is named in POLY_SEIZE_DEVICE=<vendor>:<product>.
///                              Without a name, or for a device that must not be seized, nothing is opened
///     --unplug                 instead, whether unplugging the seized device releases it
///   seize-gate --listen [--seconds N]
///                              needs gui-run --attended. Seizes nothing; says which device moved
///   seize-gate --simulate-devices keyboard,only-mouse
///                              what the gate would do with invented devices; touches no real one
/// The gate seizes in a child process, `--hold`, which can be killed as a crashed app would be. The child
/// checks the device again itself, and gives it back when its parent is gone or after `holdLimit`. An alarm
/// ends it shortly after that even if it hangs, and macOS then closes the device.
enum SeizeGate {
    private static let variable = "POLY_SEIZE_DEVICE"
    fileprivate static let holdLimit = 200.0
    private static let answerTime = 5.0
    /// The system tears a killed process down on its own time.
    private static let releaseTime = 2.0
    private static let personTime = 60.0
    private static let quietTime = 2.0
    /// The person moves the mouse for at least this long and this far: two inches of a usual mouse.
    private static let leastTime = 3.0
    private static let enoughMovement = 2000

    @MainActor
    static func run(_ arguments: [String]) async -> Int32 {
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        }
        if arguments.contains("--simulate-devices") { return simulate(value("--simulate-devices") ?? "") }
        if arguments.contains("--hold") {
            guard let name = value("--hold").flatMap({ DeviceName($0) }) else { return ExitCode.usage }
            return await hold(name, once: arguments.contains("--once"))
        }
        let missing = Grant.missing
        guard missing.isEmpty else {
            Run.say("missing grants: \(missing.map(\.rawValue).joined(separator: ", ")); run preflight")
            return ExitCode.missingGrant
        }
        if arguments.contains("--listen") {
            guard let seconds = Double(value("--seconds") ?? "10"), (3...30).contains(seconds) else {
                Run.say("--seconds takes a number from 3 to 30")
                return ExitCode.usage
            }
            return await listen(seconds)
        }
        return await measure(unplug: arguments.contains("--unplug"))
    }

    // MARK: - Passive

    @MainActor
    private static func listen(_ seconds: Double) async -> Int32 {
        guard Run.attended else {
            Run.say("--listen needs the person: scripts/gui-run --attended ProbeDriver seize-gate --listen")
            return ExitCode.usage
        }
        guard await HumanSentinel.guardRun(tag: UInt64.random(in: 1...UInt64.max)) != nil else { return ExitCode.notRun }
        let all = HIDInterface.attached()
        var candidates: [HIDInterface] = []
        for name in Set(all.map(\.name)).sorted(by: { "\($0)" < "\($1)" }) {
            guard let interfaces = try? SeizePolicy.interfaces(of: name, among: all) else { continue }
            candidates += interfaces
            Run.say("listening to \(name)")
        }
        guard !candidates.isEmpty else {
            Run.say("no device is attached that may be seized")
            return ExitCode.failure
        }
        var movement: [DeviceName: Int] = [:]
        let reader: PointerReader
        do {
            reader = try PointerReader(candidates, seize: false) { event in
                if case .moved(let name, let distance) = event { movement[name, default: 0] += distance }
            }
        } catch {
            Run.say("cannot listen: \(error)")
            return ExitCode.failure
        }
        Run.atExit { reader.close() }
        cue(.move, "nothing is seized. Move ONLY the second mouse for \(Int(seconds)) seconds")
        try? await Task.sleep(for: .seconds(seconds))
        for (name, distance) in movement { Run.write(["type": "moved", "device": "\(name)", "movement": distance], to: STDOUT_FILENO) }
        guard movement.count == 1, let name = movement.keys.first else {
            Run.say(movement.isEmpty ? "no device moved; try again" : "more than one device moved; try again with one")
            return ExitCode.failure
        }
        cue(.done, "\(name) moved. If that was the second mouse, confirm it with \(variable)=\(name)")
        return ExitCode.ok
    }

    // MARK: - Simulated

    @MainActor
    private static func simulate(_ list: String) -> Int32 {
        typealias Usage = HIDInterface.Usage
        let mouse: Set<Usage> = [Usage(1, 2), Usage(1, 1)], name = DeviceName(vendor: 0xFFFF, product: 1)
        let trackpad = HIDInterface(
            registryID: 1, name: DeviceName(vendor: 0xFFFF, product: 0), location: 1, usages: mouse.union([Usage(13, 5)]))
        func device(_ usages: Set<Usage>) -> HIDInterface { HIDInterface(registryID: 2, name: name, location: 2, usages: usages) }
        let known = [
            "keyboard": [trackpad, device([Usage(1, 6)])],
            "keyboard-mouse": [trackpad, device(mouse.union([Usage(1, 6)]))],
            "only-mouse": [device(mouse)],
            "second-mouse": [trackpad, device(mouse)],
        ]
        let wanted = list.split(separator: ",").map(String.init)
        guard !wanted.isEmpty, wanted.allSatisfy({ known[$0] != nil }) else {
            Run.say("--simulate-devices takes a list of \(known.keys.sorted().joined(separator: ", "))")
            return ExitCode.usage
        }
        var allowed = 0
        for item in wanted {
            var line: [String: Any] = ["type": "simulated", "device": item]
            do throws(SeizeRefusal) {
                line["wouldSeize"] = try SeizePolicy.interfaces(of: name, among: known[item] ?? []).count
                allowed += 1
            } catch { line["refused"] = error.rawValue }
            Run.write(line, to: STDOUT_FILENO)
        }
        Run.say("\(wanted.count - allowed) of \(wanted.count) refused; no device was opened")
        return allowed == 0 ? ExitCode.ok : ExitCode.failure
    }

    // MARK: - Child

    private enum HoldEnd { case parentGone, removed }

    @MainActor
    private static func hold(_ name: DeviceName, once: Bool) async -> Int32 {
        signal(SIGALRM, SIG_DFL)
        alarm(UInt32(once ? 2 * answerTime : holdLimit + 10))
        let ends = Inbox<HoldEnd>()
        var pending = 0
        func report() {
            if pending > 0 { Run.write(["ev": "moved", "by": pending], to: STDOUT_FILENO) }
            pending = 0
        }
        let reader: PointerReader
        do {
            reader = try PointerReader(
                SeizePolicy.interfaces(of: name, among: HIDInterface.attached()), seize: true
            ) { event in
                switch event {
                case .moved(_, let distance):
                    if pending == 0 {  // a mouse reports up to a thousand times a second
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { report() } }
                    }
                    pending += distance
                case .removed: ends.send(.removed)
                }
            }
        } catch PointerReader.Failure.refused(let code) {
            Run.write(["ev": "refused", "why": String(format: "0x%08x", UInt32(bitPattern: code))], to: STDOUT_FILENO)
            return ExitCode.failure
        } catch {
            Run.write(["ev": "notOpened", "why": "\(error)"], to: STDOUT_FILENO)
            return ExitCode.failure
        }
        Run.write(["ev": "seized"], to: STDOUT_FILENO)
        guard !once else {
            reader.close()
            return ExitCode.ok
        }
        let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        input.setEventHandler { MainActor.assumeIsolated { ends.send(.parentGone) } }
        input.resume()
        let end = await ends.next(within: holdLimit)
        input.cancel()
        reader.close()
        report()
        if end == .removed { Run.write(["ev": "removed"], to: STDOUT_FILENO) }
        return ExitCode.ok
    }

    // MARK: - Gate

    @MainActor
    private static func measure(unplug: Bool) async -> Int32 {
        let text = ProcessInfo.processInfo.environment[variable] ?? ""
        let name = DeviceName(text)
        guard text.isEmpty || name != nil else {
            Run.say("\(variable) takes <vendor>:<product>, four hexadecimal digits each")
            return ExitCode.usage
        }
        let all = HIDInterface.attached()
        var refused: String? = name == nil ? "no device named in \(variable)" : nil
        if let name {
            do throws(SeizeRefusal) { _ = try SeizePolicy.interfaces(of: name, among: all) } catch {
                refused = "\(name) must not be seized: \(error.rawValue)"
            }
        }
        if unplug, let refused {
            Run.say(refused)
            return ExitCode.usage
        }
        guard let log = GateLog(gate: "mouse-seize", settings: [:], planned: refused == nil && !unplug ? 2 : 1) else {
            return ExitCode.failure
        }
        guard let sentinel = await HumanSentinel.guardRun(tag: UInt64.random(in: 1...UInt64.max)) else {
            return ExitCode.notRun
        }
        let excuse = PointerExcuse()
        sentinel.excusePointer { excuse.applies() }
        let count = Double(SeizePolicy.deviceCount(all))
        guard refused == nil, let name else {
            let why = refused ?? "no device"
            let trial = log.start(sub: "seize", preconditions: [:])
            await Task.yield()
            trial.end(pass: false, metrics: ["deviceCount": count], notMeasured: unmeasured(["deviceCount": count], why))
            log.finish()
            Run.say("untested: \(why); no device was opened")
            return ExitCode.failure
        }
        explainSounds(unplug: unplug)
        let passed: Bool
        if unplug {
            passed = await unplugTrial(name, log)
        } else {
            guard let exits = await exitTrial(name, log) else { return ExitCode.failure }
            let seizes = await seizeTrial(name, count, log, excuse)
            passed = exits && seizes
        }
        log.finish()
        cue(.done, passed ? "done: passed" : "done: not passed")
        try? await Task.sleep(for: .seconds(1))  // the sound ends with this process
        return passed ? ExitCode.ok : ExitCode.failure
    }

    /// Needs nobody. Nil when macOS does not refuse the held device to another process: then no trial can
    /// show a release, and the person is not asked to move anything.
    @MainActor
    private static func exitTrial(_ name: DeviceName, _ log: GateLog) async -> Bool? {
        let trial = log.start(sub: "releaseOnExit", preconditions: [:])
        func end(_ metrics: [String: Double], _ why: String) async {
            let missing = ["refusedWhileHeld", "releasedAfterExit"].filter { metrics[$0] == nil }
            await Task.yield()
            trial.end(pass: false, metrics: metrics, notMeasured: Dictionary(uniqueKeysWithValues: missing.map { ($0, why) }))
            Run.say(why)
        }
        guard let holder = SeizeHolder(name, log: log), await holder.next(within: answerTime) == .seized else {
            await end(["seized": 0], "the device was not seized")
            return false
        }
        var metrics = ["seized": 1.0]
        let (refused, why) = await refusesOthers(name, log)
        metrics["refusedWhileHeld"] = refused
        holder.letGo()
        guard await holder.hasExited(within: answerTime) else {
            holder.kill()
            _ = await holder.hasExited(within: answerTime)
            await end(metrics, "the child did not exit")
            return false
        }
        guard refused == 1 else {
            await end(metrics, why)
            return nil
        }
        guard let released = await isReleased(name, log) else {
            await end(metrics, "it is unknown whether the device was released")
            return false
        }
        if !released { trial.fail(["releasedAfterExit": 0]) }
        metrics["releasedAfterExit"] = released ? 1 : 0
        trial.end(pass: released, metrics: metrics, detail: ["second": why])
        return released
    }

    @MainActor
    private static func seizeTrial(
        _ name: DeviceName, _ count: Double, _ log: GateLog, _ excuse: PointerExcuse
    ) async -> Bool {
        let trial = log.start(sub: "seize", preconditions: [:])
        let origin = NSEvent.mouseLocation
        var metrics = ["deviceCount": count], cursor = 0.0
        func end(_ pass: Bool, _ why: String = "") async -> Bool {
            if !pass { await Task.yield() }
            trial.end(pass: pass, metrics: metrics, notMeasured: unmeasured(metrics, why))
            if !why.isEmpty { Run.say(why) }
            return pass
        }
        /// The sentinel ends the run when the cursor moves, and knows whether another mouse did it. A movement
        /// that the sentinel did not see is a failure.
        func readCursor() async {
            let now = NSEvent.mouseLocation, distance = hypot(now.x - origin.x, now.y - origin.y)
            guard distance > cursor else { return }
            try? await Task.sleep(for: .seconds(1))
            if cursor == 0 { trial.fail(["systemCursorMovement": distance]) }
            cursor = distance
        }
        let holder = SeizeHolder(name, log: log)
        let answer = await holder?.next(within: answerTime)
        guard let holder, answer == .seized else {
            trial.fail([:])  // the device may be seized, and macOS did not allow it
            return await end(false, answer.map { "\($0)" } ?? "no answer")
        }
        excuse.setHeld(true)
        func letGo() async {
            excuse.setHeld(false)
            holder.letGo()
            _ = await holder.hasExited(within: answerTime)
        }
        let (refused, second) = await refusesOthers(name, log)
        metrics["refusedWhileHeld"] = refused
        guard refused == 1 else {
            await letGo()
            return await end(false, second)
        }
        cue(.move, "\(name) is seized. Move ONLY the second mouse, in wide circles, until the second sound")
        var moved = 0, told = false, stopped: SeizeHolder.Event?
        var least = Deadline(leastTime)
        let limit = Deadline(personTime)
        hold: while true {
            let event = await holder.next(within: moved == 0 ? limit.left : quietTime)
            await readCursor()
            switch event {
            case .moved(let distance):
                if moved == 0 { least = Deadline(leastTime) }
                moved += distance
                guard !told, moved >= enoughMovement, least.left <= 0 else { continue hold }
            case nil:
                if told || moved == 0 { break hold }
                if limit.left > 0 { continue hold }
            default:
                stopped = event
                break hold
            }
            told = true
            cue(.stop, "stop. Take the hand off every mouse until the third sound")
        }
        // Nothing can be said about a seizure that was given up on purpose.
        if let stopped, stopped != .ended {
            await letGo()
            return await end(false, "given up: \(stopped)")
        }
        metrics["observedMovement"] = Double(moved)
        metrics["systemCursorMovement"] = cursor
        guard moved > 0, stopped == nil else {
            await letGo()
            return await end(false, moved > 0 ? "the child ended early" : "no movement was observed")
        }
        excuse.setHeld(false)  // from here on the mouse may rightly move the cursor
        holder.kill()
        let released = await holder.hasExited(within: answerTime) ? await isReleased(name, log) : false
        if released == false { trial.fail(["releasedAfterSigkill": 0]) }
        metrics["releasedAfterSigkill"] = released.map { $0 ? 1 : 0 }
        return await end(released == true && cursor == 0, released == nil ? "it is unknown whether the device was released" : "")
    }

    @MainActor
    private static func unplugTrial(_ name: DeviceName, _ log: GateLog) async -> Bool {
        let trial = log.start(sub: "releaseOnUnplug", preconditions: [:])
        let changes = Inbox<Void>()
        let watch = DeviceChanges { changes.send(()) }
        defer { watch.stop() }
        func isAttached() -> Bool { (try? SeizePolicy.interfaces(of: name, among: HIDInterface.attached())) != nil }
        func becomes(attached: Bool) async -> Bool {
            let limit = Deadline(personTime)
            while isAttached() != attached {
                guard limit.left > 0, await changes.next(within: limit.left) != nil else { return isAttached() == attached }
            }
            return true
        }
        var metrics: [String: Double] = [:], missing: [String: String] = [:]
        func end(_ pass: Bool) async -> Bool {
            for metric in ["seized", "unplugged", "childEnded", "replugged", "releasedAfterReplug"] where metrics[metric] == nil {
                missing[metric] = "an earlier step did not happen"
            }
            await Task.yield()
            trial.end(pass: pass, metrics: metrics, notMeasured: missing)
            return pass
        }
        let holder = SeizeHolder(name, log: log)
        metrics["seized"] = await holder?.next(within: answerTime) == .seized ? 1 : 0
        guard let holder, metrics["seized"] == 1 else { return await end(false) }
        cue(.move, "\(name) is seized. Unplug it now, without moving a mouse")
        metrics["unplugged"] = await becomes(attached: false) ? 1 : 0
        guard metrics["unplugged"] == 1 else {
            holder.letGo()
            _ = await holder.hasExited(within: answerTime)
            return await end(false)
        }
        let childEnded = await holder.hasExited(within: answerTime)
        metrics["childEnded"] = childEnded ? 1 : 0
        if !childEnded {
            trial.fail(["childEnded": 0])
            holder.letGo()
        }
        cue(.stop, "unplugged. Plug it in again, and then touch no mouse until the third sound")
        metrics["replugged"] = await becomes(attached: true) ? 1 : 0
        guard metrics["replugged"] == 1 else { return await end(false) }
        let released = await isReleased(name, log)
        metrics["releasedAfterReplug"] = released.map { $0 ? 1 : 0 }
        if released == false { trial.fail(["releasedAfterReplug": 0]) }
        return await end(childEnded && released == true)
    }

    private enum Probe { case seized, refused(String), unknown(String) }

    /// Another process tries to take the device now, and gives it back at once. No answer in time is unknown.
    @MainActor
    private static func probe(_ name: DeviceName, _ log: GateLog) async -> Probe {
        guard let child = SeizeHolder(name, once: true, log: log) else { return .unknown("the child did not start") }
        let answer = await child.next(within: answerTime)
        if await !child.hasExited(within: answerTime) { child.kill() }
        return switch answer {
        case .seized: .seized
        case .refused(let code): .refused(code)
        case .notOpened(let why): .unknown(why)
        default: .unknown("no answer in time")
        }
    }

    /// 1 when macOS refuses the device to another process, 0 when it does not, nil when that is unknown.
    @MainActor
    private static func refusesOthers(_ name: DeviceName, _ log: GateLog) async -> (Double?, String) {
        switch await probe(name, log) {
        case .refused(let code): (1, "refused with " + code)
        case .seized: (0, "a second seizure is not refused, so a release cannot be shown")
        case .unknown(let why): (nil, "the second seizure was not judged: " + why)
        }
    }

    /// Nil when it is unknown.
    @MainActor
    private static func isReleased(_ name: DeviceName, _ log: GateLog) async -> Bool? {
        let limit = Deadline(releaseTime)
        var last: Probe
        repeat {
            last = await probe(name, log)
            if case .seized = last { return true }
        } while limit.left > 0
        if case .refused = last { return false }
        return nil
    }

    /// What `seize` must measure and `metrics` lacks.
    private static func unmeasured(_ metrics: [String: Double], _ why: String) -> [String: String] {
        let needed = ["observedMovement", "systemCursorMovement", "refusedWhileHeld", "releasedAfterSigkill"]
        return Dictionary(uniqueKeysWithValues: needed.filter { metrics[$0] == nil }.map { ($0, why) })
    }

    /// macOS sounds that are easy to tell apart: high, deep, and long.
    private enum Sound: String { case move = "Ping", stop = "Basso", done = "Glass" }

    /// The person looks at the mouse and not at the terminal.
    @MainActor
    private static func cue(_ sound: Sound, _ text: String) {
        Run.say(text)
        if NSSound(named: sound.rawValue)?.play() != true { NSSound.beep() }
    }

    private static func explainSounds(unplug: Bool) {
        Run.say("first sound, high (Ping): " + (unplug ? "unplug the second mouse" : "move only the second mouse"))
        Run.say("second sound, deep (Basso): " + (unplug ? "plug it in again" : "stop, and take the hand off every mouse"))
        Run.say("third sound, long (Glass): done. Without it, the run was cut off and is repeated")
    }
}

/// Whether a movement of the cursor is shown not to come from the seized device.
private final class PointerExcuse: @unchecked Sendable {
    private static let around = 0.1
    private let condition = NSCondition()
    private var isHeld = false
    private var otherMovedAt = -Double.infinity

    func setHeld(_ held: Bool) { condition.withLock { isHeld = held } }

    func otherMoved() {
        condition.withLock {
            otherMovedAt = ProcessInfo.processInfo.systemUptime
            condition.broadcast()
        }
    }

    /// While the device is held, only a movement of the other mouse at the same time counts. Its report may
    /// arrive a little later than the event of the cursor.
    func applies() -> Bool {
        condition.withLock {
            let since = ProcessInfo.processInfo.systemUptime - Self.around, until = Date(timeIntervalSinceNow: Self.around)
            while isHeld && otherMovedAt < since {
                if !condition.wait(until: until) { return !isHeld || otherMovedAt >= since }
            }
            return true
        }
    }
}

private struct Deadline {
    private let end: Double

    init(_ seconds: Double) { end = ProcessInfo.processInfo.systemUptime + seconds }

    var left: Double { max(0, end - ProcessInfo.processInfo.systemUptime) }
}

/// Events in order, for one reader.
@MainActor
private final class Inbox<Event: Sendable> {
    private var waiting: [Event] = []
    private var reader: CheckedContinuation<Event?, Never>?
    private var generation = 0

    func send(_ event: Event) {
        guard let reader else { return waiting.append(event) }
        self.reader = nil
        reader.resume(returning: event)
    }

    /// Nil when nothing arrives in time.
    func next(within seconds: Double) async -> Event? {
        if !waiting.isEmpty { return waiting.removeFirst() }
        generation += 1
        let current = generation
        return await withCheckedContinuation { continuation in
            reader = continuation
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                MainActor.assumeIsolated {
                    guard current == self.generation, let reader = self.reader else { return }
                    self.reader = nil
                    reader.resume(returning: nil)
                }
            }
        }
    }
}

/// The child process that holds the device; see `SeizeGate.hold`.
@MainActor
private final class SeizeHolder {
    /// `refused` is the answer of macOS; `notOpened` means that it was not asked.
    enum Event: Equatable, Sendable { case seized, refused(String), notOpened(String), moved(Int), removed, ended }

    private(set) var exited = false
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let events = Inbox<Event>()
    private let exits = Inbox<Void>()
    private var pending = Data()
    private var source: (any DispatchSourceRead)?

    init?(_ name: DeviceName, once: Bool = false, log: GateLog) {
        guard let executable = Bundle.main.executableURL else { return nil }
        process.executableURL = executable
        process.arguments = ["seize-gate", "--hold", "\(name)"] + (once ? ["--once"] : [])
        // The run files belong to this process alone.
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("POLY_") }
        process.standardInput = input
        process.standardOutput = output
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.end() } }
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: output.fileHandleForReading.fileDescriptor, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { _ = self?.read() } }
        source.resume()
        self.source = source
        do { try process.run() } catch {
            source.cancel()
            return nil
        }
        log.process(process.processIdentifier, role: .app)
        Run.atExit { [weak self] in self?.kill() }
    }

    func next(within seconds: Double) async -> Event? { await events.next(within: seconds) }

    /// Asks the child to give the device back and exit.
    func letGo() { try? input.fileHandleForWriting.close() }

    func kill() {
        if !exited { Darwin.kill(process.processIdentifier, SIGKILL) }
    }

    func hasExited(within seconds: Double) async -> Bool {
        if !exited { _ = await exits.next(within: seconds) }
        return exited
    }

    @discardableResult
    private func read() -> Bool {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
        guard n > 0 else {
            source?.cancel()
            return false
        }
        pending.append(contentsOf: buffer[0..<n])
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            pending.removeSubrange(pending.startIndex...newline)
            guard let fields = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            switch fields["ev"] as? String {
            case "seized": events.send(.seized)
            case "refused": events.send(.refused(fields["why"] as? String ?? ""))
            case "notOpened": events.send(.notOpened(fields["why"] as? String ?? ""))
            case "moved": events.send(.moved(fields["by"] as? Int ?? 0))
            case "removed": events.send(.removed)
            default: break
            }
        }
        return true
    }

    /// The child is gone, so reading what it still said ends.
    private func end() {
        while read() {}
        exited = true
        events.send(.ended)
        exits.send(())
    }
}
