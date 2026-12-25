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

/// The windows of the ProbeTargets that this run started. Every other window belongs to the person: an agent does
/// not learn of it, and nothing here acts in it or reads it.
final class TestWindows: Sendable {
    /// One process of ProbeTarget with the windows that agents may know of, by their names in the scenario.
    struct Target: Sendable {
        let process: RunProcess
        let names: [UInt32: String]
    }

    private let targets: [Target]
    private let lookUp: RunProcess.LookUp
    private let refused = Mutex(0)

    init(of targets: [Target], lookUp: @escaping RunProcess.LookUp = RunProcess.running) {
        self.targets = targets
        self.lookUp = lookUp
    }

    /// Nil for a window of anybody else, also when ProbeTarget ended and its identifier was given to another process.
    func name(of window: WindowRef) -> String? {
        guard let known = target(of: window), lookUp(window.pid) == known.process else { return nil }
        return known.names[window.windowID]
    }

    private func target(of window: WindowRef) -> Target? { targets.first { $0.process.pid == window.pid } }

    /// How often the product was about to touch another window. The list hides them all, so this stays zero.
    var breaches: Int { refused.withLock { $0 } }

    fileprivate func admits(_ window: WindowRef) -> Bool {
        if name(of: window) != nil { return true }
        // Without ProbeTarget its windows are refused as well, but then the product did not mean another one.
        if target(of: window)?.names[window.windowID] == nil { refused.withLock { $0 += 1 } }
        return false
    }
}

extension AppEdges {
    /// Agents learn of the test windows and get no other, so no title of the person leaves this Mac. Whatever the app acts
    /// and reads with looks at the window again.
    mutating func confine(to fence: TestWindows) {
        hides = { fence.name(of: $0) == nil }
        drivers.backends = drivers.backends.map { FencedBackend(backend: $0, fence: fence) }
        drivers.readers = drivers.readers.map { FencedReader(reader: $0, fence: fence) }
    }
}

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

/// The app reads the elements before it takes a picture, so this holds for pictures too.
struct FencedReader: WindowReader {
    let reader: any WindowReader
    let fence: TestWindows

    func reads(_ window: WindowRef) -> Bool { reader.reads(window) }

    func elements(of window: WindowRef) async throws(PerceptionError) -> (all: [ObservedElement], blockedBy: WindowBlocker?) {
        guard fence.admits(window) else { throw .windowGone }
        return try await reader.elements(of: window)
    }

    func waitFor(_ condition: Condition, in window: WindowRef) async throws(PerceptionError) -> Observation {
        guard fence.admits(window) else { throw .windowGone }
        return try await reader.waitFor(condition, in: window)
    }

    func facts(about target: Target?, in window: WindowRef) async -> TargetAnswer {
        guard fence.admits(window) else { return .unknown }
        return await reader.facts(about: target, in: window)
    }
}
