import Darwin

/// A running process, told from a later one with the same identifier. Note it when the process was started or proved
/// itself: NSRunningApplication says -1 while it has no process, and a signal to -1 reaches every process of the person.
public struct KnownProcess: Hashable, Sendable {
    public let pid: Int32
    public let start: ProcessStart
    public let executable: String

    /// Nil unless the process runs `program`, a full path; for this process, and for 1 and below, which name no single
    /// process.
    public init?(_ pid: Int32, running program: String) {
        // The system names a program without the links that lead to it.
        guard let resolved = realpath(program, nil) else { return nil }
        defer { free(resolved) }
        self.init(pid, running: String(cString: resolved), .live)
    }

    init?(_ pid: Int32, running program: String, _ calls: ProcessCalls) {
        guard pid > 1, pid != calls.ownIdentifier, program.hasPrefix("/"), let facts = calls.facts(pid), facts.executable == program
        else { return nil }
        (self.pid, start, executable) = (pid, facts.start, program)
    }
}

/// The only place that sends a signal. A test reads the sources for any other.
public enum ProcessSignal {
    /// Who the process has to be, asked again directly before the signal.
    public enum Expected: Sendable {
        /// Started by this process and not reaped yet, so its identifier cannot belong to another one.
        case ownChild(Int32)
        case known(KnownProcess)

        public var pid: Int32 {
            switch self {
            case .ownChild(let pid): pid
            case .known(let process): process.pid
            }
        }
    }

    /// Whether it was sent. Nothing is sent to 1 and below, to this process, or to a process that is not the expected one.
    @discardableResult
    public static func send(_ signal: Int32, to expected: Expected) -> Bool { send(signal, to: expected, .live) }

    static func send(_ signal: Int32, to expected: Expected, _ calls: ProcessCalls) -> Bool {
        let pid = expected.pid
        guard signal > 0, pid > 1, pid != calls.ownIdentifier, let facts = calls.facts(pid) else { return false }
        switch expected {
        case .ownChild: guard facts.parent == calls.ownIdentifier else { return false }
        case .known(let process): guard facts.start == process.start, facts.executable == process.executable else { return false }
        }
        return calls.send(pid, signal) == 0
    }

    /// Whether any process has this identifier, also one that has ended and was not reaped. Nil for 1 and below: a
    /// question to -1 would be answered for all processes together. It sends nothing.
    public static func isRunning(_ pid: Int32) -> Bool? { isRunning(pid, .live) }

    static func isRunning(_ pid: Int32, _ calls: ProcessCalls) -> Bool? { pid > 1 ? calls.facts(pid) != nil : nil }
}

struct ProcessFacts: Sendable {
    let parent: Int32
    let start: ProcessStart
    /// Nil when it has ended and was not reaped.
    let executable: String?
}

/// What tests replace, so that none of them sends a signal.
struct ProcessCalls: Sendable {
    let ownIdentifier: Int32
    let facts: @Sendable (Int32) -> ProcessFacts?
    let send: @Sendable (_ pid: Int32, _ signal: Int32) -> Int32

    static let live = ProcessCalls(ownIdentifier: getpid(), facts: facts(of:), send: { Darwin.kill($0, $1) })

    private static func facts(of pid: Int32) -> ProcessFacts? {
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&query, UInt32(query.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        return ProcessFacts(
            parent: info.kp_eproc.e_ppid, start: ProcessStart(seconds: UInt64(start.tv_sec), microseconds: UInt64(start.tv_usec)),
            executable: length > 0 ? String(decoding: path[..<Int(length)], as: UTF8.self) : nil)
    }
}
