import CryptoKit
import Darwin
import Foundation
import os

/// Writes the JSONL log that scripts/check-gates recomputes verdicts from (Gates/README.md).
/// It records facts only; the checker alone decides which trials count. One log per run, on
/// standard output: the meta line, the harness processes, the trials, and a closing summary or
/// abort line. A log without a closing line, or with fewer trials than planned, cannot support go.
final class GateLog: @unchecked Sendable {
    enum Role: String { case driver, target, app }
    enum AbortCause: String { case humanInput, tapLost, signal, runnerGone, timeout }

    /// An activation by a process shown to be outside the harness; see `outsideActivation`.
    struct Interference {
        fileprivate let json: [String: Any]
    }

    private static let active = OSAllocatedUnfairLock<GateLog?>(initialState: nil)
    private let lock = NSLock()
    private let startedAt = Date().timeIntervalSince1970
    private var harness: Set<pid_t> = []
    private var lastIndex: [String: Int] = [:]
    private var trials = 0
    private var passes = 0
    private var lastTime = 0.0
    private var closed = false

    /// `planned` is the number of trials this run sets out to record.
    init(gate: String, settings: [String: Any], planned: Int, batch: Int = 1) {
        write([
            "type": "meta", "gate": gate, "osBuild": Self.osBuild, "build": Self.build, "settings": settings,
            "batch": batch, "runId": UUID().uuidString, "startedAt": startedAt, "planned": planned,
        ])
        process(getpid(), role: .driver)
        Self.active.withLock { $0 = self }
    }

    /// Declares a process the harness launched or activates on purpose. What it does is an outcome.
    func process(_ pid: pid_t, role: Role) {
        lock.withLock { _ = harness.insert(pid) }
        write(["type": "process", "pid": Int(pid), "role": role.rawValue])
    }

    /// Records one trial; true when it acted without interference. A trial whose precondition failed
    /// did not act, so it takes no metrics. A required metric that could not be measured goes into
    /// `notMeasured` with the reason, never into `metrics`.
    @discardableResult
    func trial(
        sub: String, preconditions: [String: Bool], interference: [Interference] = [], pass: Bool = false,
        metrics: [String: Double] = [:], notMeasured: [String: String] = [:], variant: String? = nil,
        detail: [String: Any] = [:]
    ) -> Bool {
        let acted = preconditions.values.allSatisfy { $0 }
        precondition(acted || (metrics.isEmpty && notMeasured.isEmpty && !pass), "a trial that did not act has no outcome")
        var line: [String: Any] = [
            "type": "trial", "sub": sub, "preconditions": preconditions, "interference": interference.map(\.json),
            "pass": pass, "metrics": metrics,
        ]
        if !notMeasured.isEmpty { line["notMeasured"] = notMeasured }
        if let variant { line["variant"] = variant }
        if !detail.isEmpty { line["detail"] = detail }
        lock.withLock {
            guard !closed else { return }
            lastIndex[sub, default: 0] += 1
            trials += 1
            if pass { passes += 1 }
            line["index"] = lastIndex[sub]
            line["t"] = nextTime()
            Self.emit(line)
        }
        return acted && interference.isEmpty
    }

    func note(_ text: String, detail: [String: Any] = [:]) {
        var line: [String: Any] = ["type": "note", "text": text]
        if !detail.isEmpty { line["detail"] = detail }
        write(line)
    }

    /// Closes the log of a run that did what it set out to do, whatever the trials showed.
    func finish(detail: [String: Any] = [:]) {
        lock.withLock {
            guard !closed else { return }
            closed = true
            var line: [String: Any] = ["type": "summary", "t": nextTime(), "trials": trials, "passes": passes]
            if !detail.isEmpty { line["detail"] = detail }
            Self.emit(line)
        }
    }

    /// Closes the log of the current run, if there is one, with the cause that ended it. Any thread
    /// may call it; it gives up after 0.2 s rather than wait for a thread that hangs while writing.
    static func abortActive(_ cause: AbortCause) {
        guard let log = active.withLock({ $0 }), log.lock.lock(before: Date(timeIntervalSinceNow: 0.2)) else { return }
        defer { log.lock.unlock() }
        guard !log.closed else { return }
        log.closed = true
        emit(["type": "abort", "t": log.nextTime(), "cause": cause.rawValue])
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

    /// Strictly increasing within the log; call it with the lock held.
    private func nextTime() -> Double {
        lastTime = max(Date().timeIntervalSince1970, max(lastTime, startedAt) + 1e-5)
        return lastTime
    }

    private func write(_ line: [String: Any]) {
        lock.withLock { if !closed { Self.emit(line) } }
    }

    private static func emit(_ object: [String: Any]) {
        Run.write(object, to: STDOUT_FILENO)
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
    static let build: String = {
        guard let path = Bundle.main.executablePath, let data = FileManager.default.contents(atPath: path) else {
            return "unknown"
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }()
}
