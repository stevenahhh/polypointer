import Darwin
import MCPHost
import SeatCore
import Synchronization

/// A running process, told from a later one with the same identifier by when it started.
struct RunProcess: Hashable, Sendable {
    let pid: pid_t
    let parent: pid_t
    let startedAt: Double

    typealias LookUp = @Sendable (pid_t) -> RunProcess?
    static let running: LookUp = { pid in
        GateLog.processInfo(pid).map { RunProcess(pid: pid, parent: $0.parent, startedAt: $0.startedAt) }
    }
}

/// The windows of the ProbeTarget that this run started. Every other window belongs to the person: an agent does
/// not learn of it, and nothing here acts in it or reads it.
final class TestWindows: Sendable {
    private let target: RunProcess
    private let names: [UInt32: String]
    private let lookUp: RunProcess.LookUp
    private let refused = Mutex(0)

    init(of target: RunProcess, names: [UInt32: String], lookUp: @escaping RunProcess.LookUp = RunProcess.running) {
        self.target = target
        self.names = names
        self.lookUp = lookUp
    }

    /// Nil for a window of anybody else, also when ProbeTarget ended and its identifier was given to another process.
    func name(of window: WindowRef) -> String? {
        guard window.pid == target.pid, lookUp(window.pid) == target else { return nil }
        return names[window.windowID]
    }

    /// How often the product was about to touch another window. The list hides them all, so this stays zero.
    var breaches: Int { refused.withLock { $0 } }

    fileprivate func admits(_ window: WindowRef) -> Bool {
        if name(of: window) != nil { return true }
        // Without ProbeTarget its windows are refused as well, but then the product did not mean another one.
        if window.pid != target.pid || names[window.windowID] == nil { refused.withLock { $0 += 1 } }
        return false
    }
}

/// Before the lease: agents see and get only the test windows. Titles of the person never leave this Mac.
struct FencedWindows: WindowListing {
    let all: any WindowListing
    let fence: TestWindows

    func windows() async throws(PerceptionError) -> [WindowDescription] {
        try await all.windows().filter { fence.name(of: $0.window) != nil }
    }
}

/// Again before each action.
struct FencedBackend: InputBackend {
    let backend: any InputBackend
    let fence: TestWindows

    var kind: BackendKind { backend.kind }

    func offer(_ intent: Intent, context: OfferContext) -> Offer? {
        fence.admits(context.window) ? backend.offer(intent, context: context) : nil
    }

    func perform(_ intent: Intent, permit: borrowing ActionPermit) async throws(ActionError) -> Delivery {
        guard fence.admits(permit.window) else { throw .notDispatched(.leaseLost) }
        return try await backend.perform(intent, permit: permit)
    }

    func releaseAll(seat: SeatID) async { await backend.releaseAll(seat: seat) }
}

struct FencedObserver: WindowObserving {
    let observer: any WindowObserving
    let fence: TestWindows

    func observe(_ window: WindowRef, includeImage: Bool) async throws(PerceptionError) -> WindowObservation {
        guard fence.admits(window) else { throw .windowGone }
        return try await observer.observe(window, includeImage: includeImage)
    }

    func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation {
        guard fence.admits(window) else { throw .windowGone }
        return try await observer.waitFor(condition, in: window)
    }
}
