import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import os

/// Writes the JSONL log that scripts/check-gates recomputes verdicts from (Gates/README.md).
/// It records facts only; the checker alone decides which trials count. One log per run: the meta
/// line, the harness processes, a start and an end line per trial, and a closing summary or abort
/// line. Each line goes to a new file `<gate>-<number>.jsonl` in POLY_LOG_DIR, which scripts/gui-run
/// sets, in one unbuffered write, and to standard output for whoever watches the run. The file
/// survives the death of this process and of the runner; gui-run then adds the closing line.
final class GateLog: @unchecked Sendable {
    enum Role: String { case driver, target, app }
    enum AbortCause: String {
        case pointerMoved, otherPointer, humanInput, screenLocked, secureInput, tapLost, signal, runnerGone, timeout, driverStopped,
             displaysChanged
    }

    /// An activation by a process shown to be outside the harness; see `outsideActivation`.
    struct Interference {
        fileprivate let json: [String: Any]
    }

    /// A trial that has started. Until `end` the log shows it as unfinished, whatever happens.
    struct Trial {
        fileprivate let log: GateLog
        fileprivate let sub: String
        fileprivate let index: Int

        /// Records a missed bound. Call it for every one, as soon as it is known and before anything else is
        /// awaited, also directly before `end`: a sleep, a lock or an abort that comes later then does not
        /// excuse the trial, and one that came earlier is shown to have done so. `end` still follows. It is a
        /// failure in every sub-verdict: a trial that is expected to fail only ends with `pass: false`.
        func fail(_ metrics: [String: Double], detail: [String: Any] = [:]) {
            var line: [String: Any] = ["type": "fail", "sub": sub, "index": index, "metrics": metrics]
            if !detail.isEmpty { line["detail"] = detail }
            log.fail(line, metrics)
        }

        /// Records the outcome; true when the trial counts towards `planned`: nothing interfered, and the
        /// Mac neither slept nor was locked. A required metric that could not be measured goes into
        /// `notMeasured` with the reason, never into `metrics`.
        @discardableResult
        func end(
            pass: Bool, metrics: [String: Double], notMeasured: [String: String] = [:],
            interference: [Interference] = [], detail: [String: Any] = [:]
        ) -> Bool {
            var line: [String: Any] = [
                "type": "end", "sub": sub, "index": index, "interference": interference.map(\.json), "pass": pass,
                "metrics": metrics,
            ]
            if !notMeasured.isEmpty { line["notMeasured"] = notMeasured }
            if !detail.isEmpty { line["detail"] = detail }
            return log.end(line, pass: pass) && interference.isEmpty
        }
    }

    private static let active = OSAllocatedUnfairLock<GateLog?>(initialState: nil)
    private let lock = NSLock()
    private let startedAt = Date().timeIntervalSince1970
    private var harness: Set<pid_t> = []
    private var lastIndex: [String: Int] = [:]
    private var trials = 0
    private var passes = 0
    private var lastTime = 0.0
    private var awake = 0.0
    private var asleep = 0.0
    private var asleepAtStart = 0.0
    private var closedAt = 0.0
    private var failedLate: [String: Double]?  // what the running trial reported only after the abort
    private let origin = GateLog.uptime()
    private static let sleepSeconds = 0.5  // as in scripts/check-gates
    private var running = false
    private var closed = false
    private var finished = false
    private let file: Int32?
    private let readDisplays: () -> [Display]
    private var displays: [Display]
    private var changedSinceStart = false
    private var changedEver = false

    /// `planned` is the number of valid trials this run sets out to record: trials that acted without
    /// interference. Nil when the log file cannot be created; then nothing may be measured.
    init?(gate: String, settings: [String: Any], planned: Int, displays read: @escaping () -> [Display] = Display.current) {
        readDisplays = read
        displays = read()
        var number = 1
        if let directory = ProcessInfo.processInfo.environment["POLY_LOG_DIR"] {
            guard let created = Self.createFile(gate: gate, in: directory) else {
                Run.say("cannot create a new log for " + gate)
                return nil
            }
            file = created.descriptor
            number = created.number
        } else {
            file = nil
        }
        Run.writeRunFile("clock", "\(origin.awake) \(origin.asleep)")
        var meta: [String: Any] = [
            "type": "meta", "gate": gate, "number": number, "osBuild": Self.osBuild, "build": Self.build,
            "settings": settings, "startedAt": startedAt, "planned": planned,
        ]
        if Run.attended { meta["attended"] = true }
        write(meta)
        process(getpid(), role: .driver)
        note("displays", detail: Display.detail(displays))
        Self.active.withLock { $0 = self }
        // On the main run loop, before and after each change; it also notices one that is undone at once.
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            guard !flags.contains(.beginConfigurationFlag), let log = GateLog.active.withLock({ $0 }) else { return }
            let now = log.readDisplays()
            log.lock.withLock { log.look(at: now, isReconfigured: true) }
        }, nil)
    }

    /// Whether the displays changed since the log began. Points on the screen that were measured before no
    /// longer hold then.
    var displaysChanged: Bool {
        let now = readDisplays()
        return lock.withLock {
            look(at: now)
            return changedEver
        }
    }

    /// Call it with the lock held, but read the displays before, because that asks the window server.
    private func look(at now: [Display], isReconfigured: Bool = false) {
        guard !closed, isReconfigured || now != displays else { return }
        displays = now
        changedSinceStart = true
        changedEver = true
        emit(["type": "note", "text": "displays changed", "detail": Display.detail(now)])
    }

    /// The line of a trial, marked when the displays changed since the last trial started.
    private func marked(_ line: [String: Any]) -> [String: Any] {
        guard changedSinceStart else { return line }
        let others = line["interference"] as? [[String: Any]] ?? []
        return line.merging(["interference": others + [["kind": "displaysChanged"]]]) { $1 }
    }

    /// Declares a process the harness launched or activates on purpose. What it does is an outcome.
    func process(_ pid: pid_t, role: Role) {
        lock.withLock { _ = harness.insert(pid) }
        write(["type": "process", "pid": Int(pid), "role": role.rawValue])
    }

    /// Starts a trial: call it after checking the preconditions and before the trial acts. It does not
    /// return once the log is closed, so no trial can act without its start line.
    @MainActor
    func start(sub: String, preconditions: [String: Bool], variant: String? = nil) -> Trial {
        precondition(preconditions.values.allSatisfy { $0 }, "a trial whose precondition failed is skipped")
        return Trial(log: self, sub: sub, index: begin(["type": "start"], sub, preconditions, variant))
    }

    /// Records a trial that did not act because a precondition failed.
    @MainActor
    func skip(
        sub: String, preconditions: [String: Bool], interference: [Interference] = [], variant: String? = nil
    ) {
        precondition(preconditions.values.contains(false), "a trial whose preconditions hold is started")
        var line: [String: Any] = ["type": "skip", "interference": interference.map(\.json)]
        if ScreenLock.isOn { line["locked"] = true }
        _ = begin(line, sub, preconditions, variant)
    }

    @MainActor
    private func begin(
        _ fields: [String: Any], _ sub: String, _ preconditions: [String: Bool], _ variant: String?
    ) -> Int {
        var line = fields
        line["sub"] = sub
        line["preconditions"] = preconditions
        if let variant { line["variant"] = variant }
        let now = readDisplays()
        let begun = lock.withLock { () -> Int? in
            guard !closed else { return nil }
            look(at: now)
            precondition(!running, "the previous trial has not ended")
            let index = lastIndex[sub, default: 0] + 1
            lastIndex[sub] = index
            trials += 1
            running = fields["type"] as? String == "start"
            failedLate = nil
            line["index"] = index
            if !running { line = marked(line) }
            changedSinceStart = false
            emit(line.merging(clock()) { $1 })
            asleepAtStart = asleep
            return index
        }
        guard let begun else {
            Run.say("the log is closed, so no further trial starts")
            Run.finish(lock.withLock { finished } ? ExitCode.failure : ExitCode.notRun)
        }
        return begun
    }

    /// After an abort, a failure that was known before it is still written, behind the abort line.
    private func fail(_ line: [String: Any], _ metrics: [String: Double]) {
        let known = Self.uptime().awake, locked = ScreenLock.isOn
        lock.withLock {
            precondition(running, "no trial is running")
            guard !closed || known < closedAt else {
                failedLate = (failedLate ?? [:]).merging(metrics) { $1 }
                return Run.say("a trial failed after its log was closed, which shows it as unfinished")
            }
            emit(stamped(line, locked))
        }
    }

    private func stamped(_ line: [String: Any], _ locked: Bool) -> [String: Any] {
        line.merging(clock()) { $1 }.merging(locked ? ["locked": true] : [:]) { $1 }
    }

    /// A failed trial that ends after an abort leaves a fail line behind the abort line, because nothing
    /// shows that the abort came first. `late` names the bounds for which `fail` has shown it.
    private func end(_ line: [String: Any], pass: Bool) -> Bool {
        let locked = ScreenLock.isOn, now = readDisplays()
        return lock.withLock {
            look(at: now)
            guard !closed else {
                Run.say("a trial ended (pass \(pass)) after its log was closed, which shows it as unfinished")
                if !pass && running {
                    var kept = line.filter { !["pass", "interference"].contains($0.key) }
                    kept["type"] = "fail"
                    kept["atEnd"] = true
                    if let failedLate { kept["late"] = failedLate }
                    emit(stamped(kept, locked))
                }
                running = false
                return false
            }
            running = false
            if pass { passes += 1 }
            emit(stamped(marked(line), locked))
            return !locked && !changedSinceStart && asleep - asleepAtStart < Self.sleepSeconds
        }
    }

    func note(_ text: String, detail: [String: Any] = [:]) {
        var line: [String: Any] = ["type": "note", "text": text]
        if !detail.isEmpty { line["detail"] = detail }
        write(line)
    }

    /// Closes the log of a run that did what it set out to do, whatever the trials showed. A run that
    /// gives up returns an exit code instead, and `Run.finish` closes the log as driverStopped.
    func finish(detail: [String: Any] = [:]) {
        lock.withLock {
            guard !closed else { return }
            precondition(!running, "the last trial has not ended")
            closed = true
            finished = true
            var line: [String: Any] = ["type": "summary", "trials": trials, "passes": passes]
            if !detail.isEmpty { line["detail"] = detail }
            emit(line.merging(clock()) { $1 })
        }
    }

    /// Closes the log of the current run, if there is one, with the cause that ended it. Any thread
    /// may call it; it gives up after 0.2 s rather than wait for a thread that hangs while writing.
    static func abortActive(_ cause: AbortCause, detail: [String: Any] = [:]) {
        let now = uptime().awake
        guard let log = active.withLock({ $0 }), log.lock.lock(before: Date(timeIntervalSinceNow: 0.2)) else { return }
        defer { log.lock.unlock() }
        guard !log.closed else { return }
        log.closed = true
        log.closedAt = now
        var line: [String: Any] = ["type": "abort", "cause": cause.rawValue]
        if !detail.isEmpty { line["detail"] = detail }
        log.emit(log.clock().merging(line) { $1 })
    }

    /// Records that the harness is about to post an event without its tag. False when that cannot be
    /// recorded, or when the log lies where gates are judged; then nothing may be posted.
    static func recordAnnouncement(of kind: String) -> Bool {
        guard let log = active.withLock({ $0 }) else { return false }
        if ProcessInfo.processInfo.environment["POLY_LOG_DIR"]?.hasSuffix("/Gates/logs") == true {
            Run.say("a gate cannot announce events")
            return false
        }
        return log.lock.withLock {
            guard !log.closed else { return false }
            log.emit(log.clock().merging(["type": "announced", "kind": kind]) { $1 })
            return true
        }
    }

    /// The activation of `pid` as interference, or nil when the process is not shown to be outside the
    /// harness: it belongs to the harness or descends from it, started during this run, or is gone.
    func outsideActivation(_ pid: pid_t) -> Interference? {
        guard let first = Self.processInfo(pid), first.startedAt < startedAt else { return nil }
        var ancestors: [pid_t] = [first.parent]
        while let last = ancestors.last, last != 1 {
            guard last > 1, ancestors.count < 64, let next = Self.processInfo(last) else { return nil }
            ancestors.append(next.parent)
        }
        guard lock.withLock({ harness.isDisjoint(with: ancestors + [pid]) }) else { return nil }
        return Interference(json: [
            "kind": "otherProcessActivation", "pid": Int(pid), "startedAt": first.startedAt,
            "ancestors": ancestors.map { Int($0) },
        ])
    }

    private static func processInfo(_ pid: pid_t) -> (parent: pid_t, startedAt: Double)? {
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&query, UInt32(query.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return (info.kp_eproc.e_ppid, Double(start.tv_sec) + Double(start.tv_usec) / 1e6)
    }

    /// Seconds this Mac was awake and asleep since it started. They never go into a log, which would show
    /// when that was.
    private static func uptime() -> (awake: Double, asleep: Double) {
        func seconds(_ id: clockid_t) -> Double { Double(clock_gettime_nsec_np(id)) / 1e9 }
        var now = 0.0, both = 0.0
        repeat {
            now = seconds(CLOCK_UPTIME_RAW)
            both = seconds(CLOCK_MONOTONIC_RAW)
        } while seconds(CLOCK_UPTIME_RAW) - now >= 0.001  // interrupted between the two readings
        return (now, both - now)
    }

    /// Now: the wall clock `t`, strictly increasing within the log, and the seconds this Mac was awake and
    /// asleep since the log began. Durations come from `awake`, and a larger `asleep` proves a sleep. Call
    /// it with the lock held.
    private func clock() -> [String: Any] {
        func rounded(_ seconds: Double) -> Double { (seconds * 1000).rounded() / 1000 }
        let now = Self.uptime()
        lastTime = max(Date().timeIntervalSince1970, max(lastTime, startedAt) + 1e-5)
        awake = max(awake, rounded(now.awake - origin.awake))
        asleep = max(asleep, rounded(now.asleep - origin.asleep))
        return ["t": lastTime, "awake": awake, "asleep": asleep]
    }

    private func write(_ line: [String: Any]) {
        lock.withLock { if !closed { emit(line) } }
    }

    /// Call it with the lock held. A run whose log cannot be written must not go on.
    private func emit(_ object: [String: Any]) {
        if let file, !Run.write(object, to: file) {
            Run.say("cannot write the log; stopping")
            _exit(ExitCode.failure)
        }
        Run.write(object, to: STDOUT_FILENO)
    }

    /// Creates the next `<gate>-<number>.jsonl`. O_EXCL: an existing log is never opened for writing.
    private static func createFile(gate: String, in directory: String) -> (descriptor: Int32, number: Int)? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return nil }
        let numbers = names.filter { $0.hasPrefix("\(gate)-") && $0.hasSuffix(".jsonl") }
            .compactMap { Int($0.dropFirst(gate.count + 1).dropLast(6)) }
        var number = (numbers.max() ?? 0) + 1
        while true {
            let path = "\(directory)/\(gate)-\(number).jsonl"
            let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_APPEND, 0o644)
            if descriptor >= 0 {
                Run.writeRunFile("log", path)
                return (descriptor, number)
            }
            guard errno == EEXIST else { return nil }
            number += 1
        }
    }

    static let osBuild: String = {
        var size = 0
        sysctlbyname("kern.osversion", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("kern.osversion", &buffer, &size, nil, 0)
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }()

    /// First 16 hex digits of the SHA-256 of this executable: batches are summed only when they
    /// share it. The checker refuses the "unknown" of an unreadable executable.
    static let build = Bundle.main.executablePath.map(build(of:)) ?? "unknown"

    /// The same for the program at a path.
    static func build(of path: String) -> String {
        guard let data = FileManager.default.contents(atPath: path) else {
            return "unknown"
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }
}
